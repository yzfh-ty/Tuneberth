import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/app/app_owner_maintenance.dart';
import 'package:tuneberth/app/app_process_services.dart';
import 'package:tuneberth/core/owner/owner_client.dart';
import 'package:tuneberth/core/owner/owner_maintenance.dart';
import 'package:tuneberth/core/owner/owner_rpc.dart';
import 'package:tuneberth/core/owner/owner_wire.dart';
import 'package:tuneberth/features/playback/domain/system_media_session.dart';
import 'package:tuneberth/features/offline/domain/android_offline_storage.dart';
import 'package:tuneberth/features/offline/domain/offline_media_store.dart';

const _boot = 'process-maintenance-owner';
const _connection = 'process-maintenance-connection';
const _nonce = 'restore-attempt';
const _status = {'recoveryRequired': false, 'persistentBlocked': false};

final class _Transport implements OwnerTransport {
  _Transport() {
    server = OwnerWireServer(
      bootId: _boot,
      dispatch: (operation, payload, context) async {
        requests.add((operation, Map.of(payload), context.connectionId));
        if (!(requestEntered?.isCompleted ?? true)) requestEntered!.complete();
        await requestGate?.future;
        if (operation.startsWith('storage.') && storageDispatch != null) {
          return storageDispatch!(operation, payload);
        }
        if (operation == 'maintenance.acquire') {
          final nonce = payload['nonce']! as String;
          return leases
              .putIfAbsent(
                nonce,
                () => BackupRestoreMaintenanceLease(
                  bootId: _boot,
                  connectionId: context.connectionId,
                  generation: leases.length + 1,
                  token: List.filled(64, 'a').join(),
                  nonce: nonce,
                ),
              )
              .toJson();
        }
        if (operation == 'maintenance.release') {
          released.add(
            BackupRestoreMaintenanceLease.fromJson(
              (payload['lease']! as Map).cast<String, Object?>(),
            ),
          );
          return maintenanceStatus;
        }
        if (operation == 'maintenance.retire') {
          retired.add(
            BackupRestoreMaintenanceLease.fromJson(
              (payload['lease']! as Map).cast<String, Object?>(),
            ),
          );
          return {
            'lease': payload['lease'],
            'status': {'recoveryRequired': true, 'persistentBlocked': false},
          };
        }
        if (operation != 'maintenance.status' &&
            operation != 'maintenance.refresh') {
          throw StateError('Ordinary Owner operation escaped maintenance');
        }
        return maintenanceStatus;
      },
      sendEvent: (_, frame) => eventController.add(frame),
    );
  }

  late final OwnerWireServer server;
  final eventController = StreamController<String>.broadcast(sync: true);
  final disconnectController = StreamController<void>.broadcast(sync: true);
  final requests = <(String, Map<String, Object?>, String)>[];
  final leases = <String, BackupRestoreMaintenanceLease>{};
  final released = <BackupRestoreMaintenanceLease>[];
  final retired = <BackupRestoreMaintenanceLease>[];
  Map<String, Object?> maintenanceStatus = Map.of(_status);
  final attachEntered = Completer<void>();
  final detachEntered = Completer<void>();
  Completer<void>? attachGate;
  Completer<void>? detachGate;
  Completer<void>? requestGate;
  Completer<void>? requestEntered;
  int attachCalls = 0;
  int detachCalls = 0;
  int detachFailures = 0;
  bool loseNextResult = false;
  bool corruptNextResult = false;
  Future<Map<String, Object?>> Function(String, Map<String, Object?>)?
  storageDispatch;

  @override
  Stream<String> get events => eventController.stream;
  @override
  Stream<void> get disconnects => disconnectController.stream;

  @override
  Future<OwnerHandshake> attach() async {
    attachCalls++;
    if (!attachEntered.isCompleted) attachEntered.complete();
    await attachGate?.future;
    return const OwnerHandshake(
      bootId: _boot,
      connectionId: _connection,
      filesPath: '/files',
      cachePath: '/cache',
    );
  }

  @override
  Future<String> exchange(String frame) async {
    final result = await server.exchange(_connection, frame);
    if (OwnerWire.decodeFrame(frame)['kind'] == 'request') {
      if (loseNextResult) {
        loseNextResult = false;
        throw PlatformException(code: 'lost_mutation_acknowledgement');
      }
      if (corruptNextResult) {
        corruptNextResult = false;
        return 'invalid-protocol-result';
      }
    }
    return result;
  }

  @override
  Future<void> detach() async {
    detachCalls++;
    if (!detachEntered.isCompleted) detachEntered.complete();
    await detachGate?.future;
    if (detachFailures > 0) {
      detachFailures--;
      throw PlatformException(code: 'native_detach_unconfirmed');
    }
    await server.detach(_connection);
  }

  Future<void> cleanUp() async {
    for (final gate in [attachGate, detachGate, requestGate]) {
      if (gate != null && !gate.isCompleted) gate.complete();
    }
    await server.close();
    await eventController.close();
    await disconnectController.close();
  }
}

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();

  late _Transport transport;
  late AppProcessServices process;
  late AppOwnerMaintenance handle;
  late int factories;

  setUp(() {
    factories = 0;
    transport = _Transport();
    process = AppProcessServices(
      createMediaSession: () async => const NoopSystemMediaSession(),
      createOwnerMaintenance: () async {
        factories++;
        return handle = AppOwnerMaintenance(transport: transport);
      },
    );
  });

  tearDown(() async {
    transport.detachFailures = 0;
    for (final gate in [
      transport.attachGate,
      transport.detachGate,
      transport.requestGate,
    ]) {
      if (gate != null && !gate.isCompleted) gate.complete();
    }
    await process.close();
    await transport.cleanUp();
  });

  test('device migration refreshes the same plan before using its current revision', () async {
    final maintenance = await process.ensureOwnerMaintenance();
    final lease = await maintenance.acquire(nonce: _nonce);
    final expected = _storageSnapshot(revision: 1);
    transport.storageDispatch = (operation, payload) async {
      if (operation == 'storage.refresh') {
        return _storageSnapshot(revision: 2).toJson();
      }
      expect(operation, 'storage.apply');
      expect(payload['expectedRevision'], 2);
      expect(payload['planId'], _planId);
      expect(payload['lease'], lease.toJson());
      return _storageSnapshot(revision: 3, completed: true).toJson();
    };
    final result = await maintenance.applyStorage(
      expected: expected,
      planId: _planId,
      lease: lease,
    );
    expect(result.pending, isNull);
    expect(result.storageGeneration, 2);
  });

  test('lost device migration ACK confirms the committed plan without applying it twice', () async {
    final maintenance = await process.ensureOwnerMaintenance();
    final lease = await maintenance.acquire(nonce: _nonce);
    final expected = _storageSnapshot(revision: 1);
    var applied = false;
    var applyCalls = 0;
    transport.storageDispatch = (operation, payload) async {
      if (operation == 'storage.refresh') {
        return _storageSnapshot(
          revision: applied ? 3 : 2,
          completed: applied,
        ).toJson();
      }
      expect(operation, 'storage.apply');
      applyCalls++;
      applied = true;
      transport.loseNextResult = true;
      return _storageSnapshot(revision: 3, completed: true).toJson();
    };
    await expectLater(
      maintenance.applyStorage(
        expected: expected,
        planId: _planId,
        lease: lease,
      ),
      throwsA(anything),
    );
    final result = await maintenance.applyStorage(
      expected: expected,
      planId: _planId,
      lease: lease,
    );
    expect(result.pending, isNull);
    expect(applyCalls, 1);
  });

  test('migration retry cannot retire a replacement plan', () async {
    final maintenance = await process.ensureOwnerMaintenance();
    final lease = await maintenance.acquire(nonce: _nonce);
    transport.storageDispatch = (operation, payload) async {
      expect(operation, 'storage.refresh');
      return _storageSnapshot(
        revision: 2,
        planId: 'dddddddddddddddddddddddddddddddd',
      ).toJson();
    };
    await expectLater(
      maintenance.applyStorage(
        expected: _storageSnapshot(revision: 1),
        planId: _planId,
        lease: lease,
      ),
      throwsA(isA<OwnerProtocolException>()),
    );
    expect(transport.requests.where((r) => r.$1 == 'storage.apply'), isEmpty);
  });

  test(
    'shutdown retirement confirms a blocked Owner and never reopens admission',
    () async {
      final maintenance = await process.ensureOwnerMaintenance();
      final lease = await maintenance.acquire(nonce: _nonce);
      final status = await maintenance.retire(lease);
      expect(status.recoveryRequired, isTrue);
      expect(maintenance.currentLease, isNull);
      expect(maintenance.releaseNeedsConfirmation, isFalse);
      await maintenance.retire(lease);
      expect(transport.retired, [lease]);
      expect(transport.released, isEmpty);
      await expectLater(maintenance.acquire(nonce: _nonce), throwsA(anything));
      await expectLater(maintenance.release(lease), throwsA(anything));
    },
  );

  test(
    'lost shutdown retirement ACK retries only the original capability',
    () async {
      final maintenance = await process.ensureOwnerMaintenance();
      final lease = await maintenance.acquire(nonce: _nonce);
      transport.loseNextResult = true;
      await expectLater(maintenance.retire(lease), throwsA(anything));
      expect(maintenance.currentLease, lease);
      expect(maintenance.releaseNeedsConfirmation, isTrue);
      final status = await maintenance.retire(lease);
      expect(status.recoveryRequired, isTrue);
      expect(transport.retired, [lease, lease]);
      expect(transport.released, isEmpty);
    },
  );

  test(
    'concurrent ensure shares one factory and actual serialized connection',
    () async {
      transport.attachGate = Completer<void>();
      final first = process.ensureOwnerMaintenance();
      final second = process.ensureOwnerMaintenance();
      expect(second, same(first));
      await transport.attachEntered.future;
      expect(factories, 1);
      expect(transport.attachCalls, 1);
      transport.attachGate!.complete();
      expect(await first, same(await second));
      expect(await process.ensureOwnerMaintenance(), same(handle));
      final status = await handle.status();
      expect(status.recoveryRequired, isFalse);
      expect(handle.bootId, _boot);
      expect(handle.connectionId, _connection);
      expect(transport.requests.single.$1, 'maintenance.status');
      expect(transport.requests.single.$3, _connection);
      expect(transport.detachCalls, 0);
    },
  );

  test(
    'graph retirement leaves maintenance connected until final process close',
    () async {
      final maintenance = await process.ensureOwnerMaintenance();
      final construction = process.retainGraphConstruction(() async {});
      final retired = Completer<void>();
      final residence = construction.completeRetained(() async {
        await retired.future;
      });
      retired.complete();
      residence.release();
      await maintenance.status();
      expect(await process.ensureOwnerMaintenance(), same(maintenance));
      expect(transport.detachCalls, 0);
      await process.close();
      expect(transport.attachCalls, 1);
      expect(transport.detachCalls, 1);
      await expectLater(
        maintenance.status(),
        throwsA(isA<OwnerUnavailableException>()),
      );
      await expectLater(process.ensureOwnerMaintenance(), throwsStateError);
    },
  );

  test('lost acquire acknowledgement retains exact nonce and connection without replay', () async {
    final maintenance = await process.ensureOwnerMaintenance();
    transport.loseNextResult = true;
    await expectLater(
      maintenance.acquire(nonce: _nonce),
      throwsA(isA<OwnerUnavailableException>()),
    );
    expect(transport.requests, hasLength(1));
    expect(transport.leases, hasLength(1));
    expect(transport.detachCalls, 0);
    expect(maintenance.acquisitionNonce, _nonce);
    await expectLater(
      maintenance.acquire(nonce: 'new-attempt'),
      throwsStateError,
    );
    expect(transport.requests, hasLength(1));

    final lease = await maintenance.acquire(nonce: _nonce);
    expect(lease, transport.leases[_nonce]);
    expect(transport.requests, hasLength(2));
    expect(transport.attachCalls, 1);
    expect(transport.detachCalls, 0);
    expect(maintenance.currentLease, lease);
    expect(transport.requests.map((request) => request.$3).toSet(), {
      _connection,
    });
    await maintenance.release(lease);
    expect(maintenance.acquisitionNonce, isNull);
    expect(maintenance.currentLease, isNull);
  });

  test('protocol uncertainty keeps the pinned native lease for explicit same nonce confirmation', () async {
    final maintenance = await process.ensureOwnerMaintenance();
    transport.corruptNextResult = true;
    await expectLater(
      maintenance.acquire(nonce: _nonce),
      throwsA(isA<OwnerProtocolException>()),
    );
    expect(transport.detachCalls, 0);
    expect(transport.attachCalls, 1);
    final lease = await maintenance.acquire(nonce: _nonce);
    expect(lease, transport.leases[_nonce]);
    expect(transport.attachCalls, 1);
    expect(transport.requests, hasLength(2));
  });

  test(
    'lost release acknowledgement is retained until explicit exact lease retry',
    () async {
      final maintenance = await process.ensureOwnerMaintenance();
      final lease = await maintenance.acquire(nonce: _nonce);
      transport.loseNextResult = true;
      await expectLater(
        maintenance.release(lease),
        throwsA(isA<OwnerUnavailableException>()),
      );
      expect(transport.released, [lease]);
      expect(maintenance.currentLease, lease);
      expect(maintenance.acquisitionNonce, _nonce);
      expect(maintenance.releaseNeedsConfirmation, isTrue);
      await expectLater(maintenance.acquire(nonce: 'next'), throwsStateError);
      await expectLater(maintenance.acquire(nonce: _nonce), throwsStateError);
      expect(transport.released, [lease]);
      await maintenance.release(lease);
      expect(transport.released, [lease, lease]);
      expect(maintenance.releaseNeedsConfirmation, isFalse);
      expect(transport.attachCalls, 1);
      expect(transport.detachCalls, 0);
      final next = await maintenance.acquire(nonce: 'next');
      expect(next.nonce, 'next');
    },
  );

  for (final flags in [
    (recoveryRequired: true, persistentBlocked: false),
    (recoveryRequired: false, persistentBlocked: true),
    (recoveryRequired: true, persistentBlocked: true),
  ]) {
    test(
      'release retains exact confirmation identity while recovery=${flags.recoveryRequired} blocked=${flags.persistentBlocked}',
      () async {
        final maintenance = await process.ensureOwnerMaintenance();
        final lease = await maintenance.acquire(nonce: _nonce);
        transport.maintenanceStatus = {
          'recoveryRequired': flags.recoveryRequired,
          'persistentBlocked': flags.persistentBlocked,
        };
        final blocked = await maintenance.release(lease);
        expect(blocked.recoveryRequired, flags.recoveryRequired);
        expect(blocked.persistentBlocked, flags.persistentBlocked);
        expect(maintenance.currentLease, lease);
        expect(maintenance.acquisitionNonce, _nonce);
        expect(maintenance.releaseNeedsConfirmation, isTrue);
        expect(transport.released, [lease]);

        await expectLater(maintenance.acquire(nonce: _nonce), throwsStateError);
        await expectLater(maintenance.acquire(nonce: 'next'), throwsStateError);
        final otherLease = BackupRestoreMaintenanceLease(
          bootId: lease.bootId,
          connectionId: lease.connectionId,
          generation: lease.generation + 1,
          token: lease.token,
          nonce: lease.nonce,
        );
        await expectLater(
          maintenance.release(otherLease),
          throwsA(isA<OwnerProtocolException>()),
        );
        expect(transport.requests, hasLength(2));

        // Refresh may explicitly recover the runtime after its durable lease
        // was already released. Neither projection proves this exact release
        // completed, so only repeating that release clears its identity.
        transport.maintenanceStatus = Map.of(_status);
        expect((await maintenance.status()).persistentBlocked, isFalse);
        expect((await maintenance.refresh()).recoveryRequired, isFalse);
        expect(maintenance.currentLease, lease);
        expect(maintenance.acquisitionNonce, _nonce);
        expect(maintenance.releaseNeedsConfirmation, isTrue);
        await expectLater(maintenance.acquire(nonce: _nonce), throwsStateError);
        await expectLater(maintenance.acquire(nonce: 'next'), throwsStateError);
        expect(transport.requests, hasLength(4));

        final open = await maintenance.release(lease);
        expect(open.recoveryRequired, isFalse);
        expect(open.persistentBlocked, isFalse);
        expect(transport.released, [lease, lease]);
        expect(maintenance.currentLease, isNull);
        expect(maintenance.acquisitionNonce, isNull);
        expect(maintenance.releaseNeedsConfirmation, isFalse);
        final next = await maintenance.acquire(nonce: 'next');
        expect(next.nonce, 'next');
        expect(transport.attachCalls, 1);
        expect(transport.detachCalls, 0);
      },
    );
  }

  for (final terminal in ['disconnect', 'closed']) {
    test(
      '$terminal permanently fences this handle without obtaining another handshake',
      () async {
        final maintenance = await process.ensureOwnerMaintenance();
        final lease = await maintenance.acquire(nonce: _nonce);
        if (terminal == 'disconnect') {
          transport.disconnectController.add(null);
        } else {
          transport.server.emit(const OwnerRpcEvent('closed', {}));
        }
        expect(maintenance.isTerminal, isTrue);
        await expectLater(
          maintenance.ensureConnected(),
          throwsA(isA<OwnerUnavailableException>()),
        );
        await expectLater(
          process.ensureOwnerMaintenance(),
          throwsA(isA<OwnerUnavailableException>()),
        );
        await expectLater(
          maintenance.acquire(nonce: _nonce),
          throwsA(isA<OwnerUnavailableException>()),
        );
        await expectLater(
          maintenance.release(lease),
          throwsA(isA<OwnerUnavailableException>()),
        );
        expect(transport.attachCalls, 1);
        expect(transport.requests, hasLength(1));
        expect(transport.detachCalls, 0);
      },
    );
  }

  test('process close waits accepted acquisition and graph drain before exact detach', () async {
    final maintenance = await process.ensureOwnerMaintenance();
    final construction = process.retainGraphConstruction(() async {});
    final retireEntered = Completer<void>();
    final retirement = Completer<void>();
    construction.completeRetained(() async {
      retireEntered.complete();
      await retirement.future;
    });
    transport.requestEntered = Completer<void>();
    transport.requestGate = Completer<void>();
    final acquiring = maintenance.acquire(nonce: _nonce);
    await transport.requestEntered!.future;
    final closing = process.close();
    await retireEntered.future;
    await expectLater(
      maintenance.status(),
      throwsA(isA<OwnerUnavailableException>()),
    );
    await expectLater(process.ensureOwnerMaintenance(), throwsStateError);
    expect(transport.detachCalls, 0);
    retirement.complete();
    await Future<void>.delayed(Duration.zero);
    expect(transport.detachCalls, 0);
    transport.requestGate!.complete();
    expect((await acquiring).nonce, _nonce);
    await closing;
    expect(transport.detachCalls, 1);
    expect(transport.requests.single.$1, 'maintenance.acquire');
  });

  test('process close waits an accepted maintenance factory without cold attachment', () async {
    final creating = Completer<AppOwnerMaintenance>();
    final other = AppProcessServices(
      createMediaSession: () async => const NoopSystemMediaSession(),
      createOwnerMaintenance: () => creating.future,
    );
    final ensuring = other.ensureOwnerMaintenance();
    final rejected = expectLater(ensuring, throwsStateError);
    final closing = other.close();
    // close gates new work synchronously while the accepted factory is still
    // blocked; it must not wait for the factory before closing admission.
    await expectLater(other.ensureOwnerMaintenance(), throwsStateError);
    await expectLater(other.acquireMediaSession(), throwsStateError);
    expect(() => other.retainGraphConstruction(() async {}), throwsStateError);
    expect(transport.attachCalls, 0);
    expect(transport.detachCalls, 0);
    var closed = false;
    unawaited(closing.then((_) => closed = true));
    await Future<void>.delayed(Duration.zero);
    expect(closed, isFalse);
    creating.complete(AppOwnerMaintenance(transport: transport));
    await rejected;
    await closing;
    expect(transport.attachCalls, 0);
    expect(transport.detachCalls, 1);
    await other.close();
  });

  test('failed final detach retains exact owner and retries without replaying maintenance', () async {
    final maintenance = await process.ensureOwnerMaintenance();
    await maintenance.acquire(nonce: _nonce);
    transport.detachFailures = 1;
    await expectLater(process.close(), throwsA(isA<PlatformException>()));
    expect(transport.detachCalls, 1);
    expect(transport.requests, hasLength(1));
    await expectLater(process.ensureOwnerMaintenance(), throwsStateError);
    await expectLater(
      maintenance.refresh(),
      throwsA(isA<OwnerUnavailableException>()),
    );
    await process.close();
    await process.close();
    expect(transport.detachCalls, 2);
    expect(transport.attachCalls, 1);
    expect(transport.requests, hasLength(1));
  });

  test('native final detach retries its saved connection after transport cleared local handshake', () async {
    const channel = MethodChannel('tuneberth/owner');
    final messenger = binding.defaultBinaryMessenger;
    final detachedIds = <String>[];
    var attaches = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'attach') {
        attaches++;
        return jsonEncode({
          'v': 1,
          'bootId': _boot,
          'connectionId': _connection,
          'filesPath': '/files',
          'cachePath': '/cache',
        });
      }
      if (call.method == 'exchange') {
        return transport.server.exchange(
          _connection,
          call.arguments! as String,
        );
      }
      if (call.method == 'detach') {
        detachedIds.add(call.arguments! as String);
        if (detachedIds.length == 1) {
          // Model failure before native ownership is changed. An ACK lost
          // after native removal remains unconfirmed by today's protocol.
          throw PlatformException(code: 'detach_before_commit');
        }
        await transport.server.detach(call.arguments! as String);
      }
      return null;
    });
    final native = AppOwnerMaintenance.live();
    try {
      await native.ensureConnected();
      final lease = await native.acquire(nonce: _nonce);
      expect(lease.connectionId, _connection);
      await expectLater(native.close(), throwsA(isA<PlatformException>()));
      expect(detachedIds, [_connection]);
      await native.close();
      await native.close();
      expect(detachedIds, [_connection, _connection]);
      expect(attaches, 1);
    } finally {
      await native.close();
      messenger.setMockMethodCallHandler(channel, null);
    }
  });
}

const _planId = 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';
const _oldStore = OfflineMediaStoreDescriptor(
  kind: OfflineMediaStoreKind.androidSaf,
  storeId: 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
  storageGeneration: 1,
  nativeStore: OfflineNativeStore(
    treeUri: 'content://provider/tree/first',
    rootUri: 'content://provider/tree/first/document/root',
    markerUri: 'content://provider/tree/first/document/marker',
    storeId: 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
    grantPersistedAtMillis: 0,
  ),
);

AndroidOfflineStorageSnapshot _storageSnapshot({
  required int revision,
  bool completed = false,
  String planId = _planId,
}) => AndroidOfflineStorageSnapshot(
  bootId: _boot,
  revision: revision,
  storageGeneration: completed ? 2 : 1,
  active: completed ? null : _oldStore,
  pending: completed
      ? null
      : AndroidOfflineStoragePlan(
          id: planId,
          source: _oldStore,
          target: null,
          targetGeneration: 2,
        ),
  health: AndroidOfflineStorageHealth.ready,
);
