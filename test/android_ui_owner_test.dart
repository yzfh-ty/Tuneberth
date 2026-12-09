import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/app/android_ui_owner.dart';
import 'package:tuneberth/app/app_dependencies.dart';
import 'package:tuneberth/core/owner/owner_client.dart';
import 'package:tuneberth/core/owner/owner_account.dart';
import 'package:tuneberth/core/owner/owner_gateway.dart';
import 'package:tuneberth/core/owner/owner_rpc.dart';
import 'package:tuneberth/core/owner/owner_wire.dart';
import 'package:tuneberth/core/storage/music_database.dart';
import 'package:tuneberth/features/library/data/android_saf_library.dart';
import 'package:tuneberth/features/library/presentation/library_controller.dart';
import 'package:tuneberth/features/offline/domain/offline_downloads.dart';
import 'package:tuneberth/features/offline/domain/android_offline_storage.dart';
import 'package:tuneberth/features/playback/data/audio_focus_playback_engine.dart';
import 'package:tuneberth/features/playback/data/media_kit_playback_engine.dart';
import 'package:tuneberth/features/playback/data/playback_http_source_bridge.dart';
import 'package:tuneberth/features/playback/data/saf_playback_engine.dart';
import 'package:tuneberth/features/playback/domain/audio_focus_session.dart';
import 'package:tuneberth/features/playback/domain/playback_engine.dart';
import 'package:tuneberth/features/playback/domain/playback_source.dart';
import 'package:tuneberth/features/playback/presentation/playback_coordinator.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'Android account, gateway and downloads share one detachable UI lease',
    () async {
      final transport = _OwnerTransport();
      final reloads = <int>[];
      final owner = AndroidUiOwner(
        initialAppId: '1001',
        reloadCatalog: (minimum) async => reloads.add(minimum),
        transport: transport,
      );
      addTearDown(() async {
        await owner.close();
        await transport.close();
      });

      await owner.initialize();
      await owner.gateway.listFolders('0');
      await owner.account.saveAppId('2002');

      expect(owner.account.appId, '2002');
      expect(owner.downloads.connectionState, OfflineConnectionState.ready);
      expect(reloads, [42]);
      expect(transport.attachments, 1);
      expect(transport.connectionIds, {'android-ui'});
      expect(
        transport.operations,
        containsAll([
          'maintenance.refresh',
          'account.snapshot',
          'account.setAppId',
          'gateway.listFolders',
          'downloads.page',
        ]),
      );
      expect(transport.operations.first, 'maintenance.refresh');

      final closing = owner.close();
      expect(identical(closing, owner.close()), isTrue);
      await closing;
      expect(transport.detachments, 1);
      expect(
        transport.operations.where((value) => value == 'account.disconnect'),
        isEmpty,
      );
      expect(
        transport.operations.where((value) => value == 'downloads.execute'),
        isEmpty,
      );
      expect(owner.client.isClosed, isTrue);
      expect(transport.server.connectionIds, isEmpty);
    },
  );

  test(
    'UI refreshes cold owner before facades and retains blocked account access',
    () async {
      final transport = _OwnerTransport()..recoveryRequired = true;
      final owner = AndroidUiOwner(
        initialAppId: '1001',
        reloadCatalog: (_) async {},
        transport: transport,
      );
      addTearDown(() async {
        await owner.close();
        await transport.close();
      });
      await owner.initialize();
      expect(transport.operations.first, 'maintenance.refresh');
      expect(transport.operations, contains('account.snapshot'));
      expect(transport.detachments, 0);
      expect(owner.account.isConnected, isTrue);
      expect(
        owner.downloads.connectionState,
        OfflineConnectionState.unavailable,
      );
      // Connection/account invalidations can ask for pages while refresh is
      // pending. The real runtime rejects them before any lazy initialization.
      transport.recoveryRequired = false;
      await owner.initialize();
      expect(owner.downloads.connectionState, OfflineConnectionState.ready);
      expect(transport.attachments, 1);
    },
  );

  test(
    'initial missing authorization keeps downloads subscribed for recovery',
    () async {
      final transport = _OwnerTransport()..authorizationReady = false;
      final reloads = <int>[];
      final owner = AndroidUiOwner(
        initialAppId: '1001',
        reloadCatalog: (minimum) async => reloads.add(minimum),
        transport: transport,
      );
      addTearDown(() async {
        await owner.close();
        await transport.close();
      });

      await owner.initialize();
      expect(
        owner.downloads.connectionState,
        OfflineConnectionState.unavailable,
      );
      expect(reloads, isEmpty);
      expect(transport.detachments, 0);

      transport.authorizationReady = true;
      transport.server.emit(OwnerRpcEvent('account', transport.accountState));
      await _until(
        () => owner.downloads.connectionState == OfflineConnectionState.ready,
      );

      expect(reloads, [42]);
      expect(owner.account.isConnected, isTrue);
      expect(transport.attachments, 1);
    },
  );

  test(
    'shared owner remains connected until native audio and settings drain',
    () async {
      final events = <String>[];
      final engine = _GatedEngine(events);
      final dependencies = AppDependencies.createInMemory(
        playbackEngine: engine,
        closePlaybackSettings: () async => events.add('settings'),
        closeOwnerConnection: () async => events.add('owner'),
      );
      final closing = dependencies.dispose();
      await engine.disposing.future;
      expect(events, ['audio-start']);

      engine.retired.complete();
      await closing;
      expect(events, ['audio-start', 'audio-end', 'settings', 'owner']);
      await dependencies.dispose();
      expect(events.where((event) => event == 'owner'), hasLength(1));
    },
  );

  test('composition drains library, playback, HTTP and SAF before owner then UI DB', () async {
    const channel = MethodChannel('tuneberth/tests/owner-saf-drain');
    final binding = TestWidgetsFlutterBinding.ensureInitialized();
    final events = <String>[];
    binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
      call,
    ) async {
      if (call.method == 'openPlayback') {
        return {
          'leaseId': 'held-descriptor',
          'uri': 'fd://99',
          'seekable': true,
        };
      }
      if (call.method == 'releasePlayback') events.add('descriptor-end');
      return null;
    });
    final transport = _OwnerTransport();
    final owner = AndroidUiOwner(
      initialAppId: '1001',
      reloadCatalog: (_) async {},
      transport: transport,
    );
    final database = await MusicDatabase.openInMemory();
    final bridge = PlaybackHttpSourceBridge();
    final lease = await bridge.open(
      PlaybackSource(
        trackId: '115:source',
        uri: Uri.https('unused.invalid', '/audio'),
      ),
    );
    final native = _GatedEngine(events, bridge: bridge);
    final saf = _DrainingSaf(channel, events);
    final engine = AudioFocusPlaybackEngine(
      engine: SafPlaybackEngine(engine: native, library: saf),
      session: _Focus(events),
    );
    final library = _DrainingLibrary(owner.account, events);
    final playback = _DrainingPlayback(engine, owner.gateway, events);
    final dependencies = AppDependencies(
      preferences: null,
      database: database,
      authSession: owner.account,
      open115Gateway: owner.gateway,
      libraryRepository: null,
      libraryController: library,
      playbackEngine: engine,
      playbackCoordinator: playback,
      safLibrary: saf,
      disposeAuthSession: owner.account.dispose,
      disposeCloudGateway: owner.gateway.dispose,
      closeOwnerConnection: () async {
        expect(
          events,
          containsAllInOrder([
            'library-end',
            'playback-end',
            'focus-end',
            'audio-end',
            'http-end',
            'descriptor-end',
            'saf-end',
          ]),
        );
        expect(await database.getAllTracks(), isEmpty);
        // The actual loopback bridge has released its listener and source.
        final reusable = await HttpServer.bind(
          InternetAddress.loopbackIPv4,
          lease.uri.port,
        );
        await reusable.close(force: true);
        events.add('owner');
        await owner.close();
      },
    );
    addTearDown(() async {
      if (!library.drain.isCompleted) library.drain.complete();
      if (!native.retired.isCompleted) native.retired.complete();
      if (!saf.drain.isCompleted) saf.drain.complete();
      await dependencies.dispose();
      await bridge.close();
      await transport.close();
      binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
    });
    await owner.initialize();
    await engine.load(
      PlaybackSource(
        trackId: 'local:saf',
        uri: Uri.parse('content://documents/audio'),
      ),
    );

    final closing = dependencies.dispose();
    await library.closing.future;
    expect(transport.detachments, 0);
    expect(events, ['library-start']);
    library.drain.complete();
    await native.disposing.future;
    expect(transport.detachments, 0);
    expect(
      events,
      containsAllInOrder(['library-end', 'playback-end', 'focus-end']),
    );
    native.retired.complete();
    await saf.closing.future;
    expect(
      events,
      containsAllInOrder(['http-end', 'descriptor-end', 'saf-start']),
    );
    expect(transport.detachments, 0);
    expect(await database.getAllTracks(), isEmpty);
    saf.drain.complete();
    await closing;

    expect(transport.detachments, 1);
    expect(events.last, 'owner');
    await expectLater(database.getAllTracks(), throwsA(anything));
  });

  test(
    'failed native retirement retains the shared connection for retry',
    () async {
      var ownerClosed = false;
      final engine = _FailingEngine();
      final dependencies = AppDependencies.createInMemory(
        playbackEngine: engine,
        closeOwnerConnection: () async => ownerClosed = true,
      );

      await expectLater(dependencies.dispose(), throwsStateError);
      expect(ownerClosed, isFalse);
      await dependencies.dispose();
      expect(ownerClosed, isTrue);
    },
  );

  test('strict activation uses status acknowledgements and confirms facade catalog before success', () async {
    final transport = _OwnerTransport();
    final reloading = Completer<void>();
    final release = Completer<void>();
    final owner = AndroidUiOwner(
      initialAppId: '1001',
      reloadCatalog: (revision) async {
        expect(revision, 42);
        if (!reloading.isCompleted) reloading.complete();
        await release.future;
      },
      transport: transport,
    );
    addTearDown(() async {
      if (!release.isCompleted) release.complete();
      await owner.close();
      await transport.close();
    });
    var initialized = false;
    final first = owner.initializeForActivation();
    expect(owner.initializeForActivation(), same(first));
    unawaited(first.then((_) => initialized = true));
    await reloading.future;
    expect(initialized, isFalse);
    await expectLater(
      owner.initialize(),
      throwsA(isA<OwnerUnavailableException>()),
    );
    release.complete();
    await first;
    expect(owner.account.isConnected, isTrue);
    expect(owner.downloads.connectionState, OfflineConnectionState.ready);
    expect(
      transport.operations.where(
        (operation) => operation == 'maintenance.status',
      ),
      hasLength(3),
    );
    expect(transport.operations, isNot(contains('maintenance.refresh')));
    expect(transport.operations, isNot(contains('maintenance.release')));
    expect(transport.attachments, 1);
    expect(transport.detachments, 0);
  });

  test('strict activation rejects a different Owner boot before account initialization', () async {
    final transport = _OwnerTransport();
    final owner = AndroidUiOwner(
      initialAppId: '1001',
      reloadCatalog: (_) async {},
      transport: transport,
    );
    addTearDown(() async {
      await owner.close();
      await transport.close();
    });
    await expectLater(
      owner.initializeForActivation(
        expectedBootId: 'different-maintenance-boot',
      ),
      throwsA(isA<OwnerUnavailableException>()),
    );
    expect(transport.operations, contains('maintenance.status'));
    expect(transport.operations, isNot(contains('account.snapshot')));
    expect(transport.attachments, 1);
    expect(transport.detachments, 0);
    await owner.initializeForActivation(expectedBootId: 'android-boot');
    expect(owner.account.isConnected, isTrue);
    expect(transport.attachments, 1);
  });

  for (final persistent in [false, true]) {
    test(
      'strict activation refuses ${persistent ? 'persistent' : 'recovery'} maintenance and explicitly retries the same connection',
      () async {
        final transport = _OwnerTransport()
          ..recoveryRequired = !persistent
          ..persistentBlocked = persistent;
        final owner = AndroidUiOwner(
          initialAppId: '1001',
          reloadCatalog: (_) async {},
          transport: transport,
        );
        addTearDown(() async {
          await owner.close();
          await transport.close();
        });
        await expectLater(
          owner.initializeForActivation(),
          throwsA(isA<OwnerUnavailableException>()),
        );
        expect(transport.operations, isNot(contains('account.snapshot')));
        expect(transport.operations, isNot(contains('maintenance.refresh')));
        expect(transport.attachments, 1);
        expect(transport.detachments, 0);
        transport
          ..recoveryRequired = false
          ..persistentBlocked = false;
        await owner.initializeForActivation();
        expect(owner.downloads.connectionState, OfflineConnectionState.ready);
        expect(transport.attachments, 1);
        expect(transport.detachments, 0);
      },
    );
  }

  test('strict account failure propagates and does not replace the UI lease on explicit retry', () async {
    final transport = _OwnerTransport()..rejectAccount = true;
    final owner = AndroidUiOwner(
      initialAppId: '1001',
      reloadCatalog: (_) async {},
      transport: transport,
    );
    addTearDown(() async {
      await owner.close();
      await transport.close();
    });
    await expectLater(
      owner.initializeForActivation(),
      throwsA(isA<OwnerUnavailableException>()),
    );
    transport.rejectAccount = false;
    await owner.initializeForActivation();
    expect(owner.account.isConnected, isTrue);
    expect(transport.attachments, 1);
    expect(transport.detachments, 0);
    expect(
      transport.operations.where(
        (operation) => operation == 'account.snapshot',
      ),
      hasLength(2),
    );
  });

  test('strict catalog acknowledgement failure remains a failure and can refresh on the same facade', () async {
    final transport = _OwnerTransport();
    var rejectReload = true;
    var reloads = 0;
    final owner = AndroidUiOwner(
      initialAppId: '1001',
      reloadCatalog: (_) async {
        reloads++;
        if (rejectReload) {
          throw StateError('Catalog acknowledgement unavailable');
        }
      },
      transport: transport,
    );
    addTearDown(() async {
      await owner.close();
      await transport.close();
    });
    await expectLater(owner.initializeForActivation(), throwsStateError);
    expect(owner.downloads.connectionState, OfflineConnectionState.unavailable);
    rejectReload = false;
    await owner.initializeForActivation();
    expect(owner.downloads.connectionState, OfflineConnectionState.ready);
    expect(reloads, greaterThanOrEqualTo(2));
    expect(transport.attachments, 1);
    expect(transport.detachments, 0);
  });

  test(
    'close drains the accepted strict activation before detaching its lease',
    () async {
      final transport = _OwnerTransport();
      final entered = Completer<void>();
      final release = Completer<void>();
      transport.onStatus = () async {
        if (!entered.isCompleted) entered.complete();
        await release.future;
      };
      final owner = AndroidUiOwner(
        initialAppId: '1001',
        reloadCatalog: (_) async {},
        transport: transport,
      );
      addTearDown(() async {
        if (!release.isCompleted) release.complete();
        await owner.close();
        await transport.close();
      });
      final initialization = owner.initializeForActivation();
      final rejected = expectLater(
        initialization,
        throwsA(isA<OwnerUnavailableException>()),
      );
      await entered.future;
      var closed = false;
      final closing = owner.close().then((_) => closed = true);
      await Future<void>.delayed(Duration.zero);
      expect(closed, isFalse);
      expect(transport.detachments, 0);
      await expectLater(
        owner.initializeForActivation(),
        throwsA(isA<OwnerUnavailableException>()),
      );
      release.complete();
      await rejected;
      await closing;
      expect(transport.detachments, 1);
      expect(transport.operations, isNot(contains('account.snapshot')));
    },
  );
}

Future<void> _until(bool Function() condition) async {
  for (var attempt = 0; attempt < 200 && !condition(); attempt++) {
    await Future<void>.delayed(Duration.zero);
  }
  expect(condition(), isTrue);
}

final class _GatedEngine extends NoopPlaybackEngine {
  _GatedEngine(this.events, {this.bridge});
  final List<String> events;
  final PlaybackHttpSourceBridge? bridge;
  final disposing = Completer<void>();
  final retired = Completer<void>();

  @override
  Future<void> dispose() async {
    events.add('audio-start');
    disposing.complete();
    await retired.future;
    await super.dispose();
    events.add('audio-end');
    if (bridge != null) {
      await bridge!.close();
      events.add('http-end');
    }
  }
}

final class _DrainingLibrary extends LibraryController {
  _DrainingLibrary(OwnerAccountFacade account, this.events)
    : super(authSession: account);
  final List<String> events;
  final closing = Completer<void>();
  final drain = Completer<void>();

  @override
  Future<void> close() async {
    events.add('library-start');
    closing.complete();
    await drain.future;
    await super.close();
    events.add('library-end');
  }
}

final class _DrainingPlayback extends PlaybackCoordinator {
  _DrainingPlayback(
    PlaybackEngine engine,
    OwnerGatewayFacade gateway,
    this.events,
  ) : super(engine: engine, cloudGateway: gateway);
  final List<String> events;

  @override
  Future<void> close() async {
    await super.close();
    events.add('playback-end');
  }
}

final class _DrainingSaf extends AndroidSafLibrary {
  _DrainingSaf(MethodChannel channel, this.events) : super(channel: channel);
  final List<String> events;
  final closing = Completer<void>();
  final drain = Completer<void>();

  @override
  Future<void> dispose() async {
    events.add('saf-start');
    closing.complete();
    await drain.future;
    await super.dispose();
    events.add('saf-end');
  }
}

final class _Focus implements AudioFocusSession {
  _Focus(this.events);
  final List<String> events;
  @override
  Stream<AudioFocusInterruption> get interruptions => const Stream.empty();
  @override
  Stream<void> get becomingNoisy => const Stream.empty();
  @override
  Future<bool> requestFocus() async => true;
  @override
  Future<void> abandonFocus() async => events.add('focus-end');
}

final class _FailingEngine extends NoopPlaybackEngine {
  bool _first = true;

  @override
  Future<void> dispose() async {
    if (_first) {
      _first = false;
      throw StateError('Native retirement is unconfirmed');
    }
    await super.dispose();
  }
}

final class _OwnerTransport implements OwnerTransport {
  _OwnerTransport() {
    server = OwnerWireServer(
      bootId: 'android-boot',
      dispatch: (operation, payload, context) async {
        operations.add(operation);
        connectionIds.add(context.connectionId);
        switch (operation) {
          case 'storage.snapshot':
          case 'storage.refresh':
            return AndroidOfflineStorageSnapshot(
              bootId: 'android-boot',
              revision: 1,
              storageGeneration: 1,
              active: null,
              pending: null,
              health: AndroidOfflineStorageHealth.ready,
            ).toJson();
          case 'maintenance.status':
            await onStatus?.call();
            return {
              'recoveryRequired': recoveryRequired,
              'persistentBlocked': persistentBlocked || recoveryRequired,
            };
          case 'maintenance.refresh':
            return {
              'recoveryRequired': recoveryRequired,
              'persistentBlocked': persistentBlocked || recoveryRequired,
            };
          case 'account.snapshot':
            if (rejectAccount) throw const OwnerUnavailableException();
            return {'state': accountState, 'value': null};
          case 'account.setAppId':
            appId = payload['value']! as String;
            revision++;
            return {'state': accountState, 'value': null};
          case 'gateway.listFolders':
            return {'folders': <Object?>[]};
          case 'downloads.page':
            if (!authorizationReady || recoveryRequired || persistentBlocked) {
              throw const OwnerUnavailableException();
            }
            return {
              'snapshotId': 'catalog-snapshot',
              'identity': {
                'bootId': 'android-boot',
                'authorizationGeneration': 9,
                'accountId': 'account',
              },
              'revision': 1,
              'catalogRevision': 42,
              'offset': 0,
              'totalEntries': 0,
              'entries': <Object?>[],
              'storageQuotaBytes': null,
              'storageCommittedBytes': 0,
            };
          case 'downloads.release':
            return {};
          default:
            throw StateError('Unexpected operation $operation');
        }
      },
      sendEvent: (_, frame) => _events.add(frame),
    );
  }

  late final OwnerWireServer server;
  final _events = StreamController<String>.broadcast(sync: true);
  final _disconnects = StreamController<void>.broadcast(sync: true);
  final operations = <String>[];
  final connectionIds = <String>{};
  int attachments = 0;
  int detachments = 0;
  int revision = 1;
  bool authorizationReady = true;
  bool recoveryRequired = false;
  bool persistentBlocked = false;
  bool rejectAccount = false;
  Future<void> Function()? onStatus;
  String appId = '1001';

  Map<String, Object?> get accountState => {
    'revision': revision,
    'ownerEpoch': 1,
    'authorizationGeneration': authorizationReady ? 9 : null,
    'status': authorizationReady ? 'connected' : 'restoring',
    'user': authorizationReady
        ? {
            'userId': 'account',
            'userName': 'Account',
            'avatarUrl': null,
            'vipLevel': '',
            'totalSpaceBytes': 0,
            'usedSpaceBytes': 0,
          }
        : null,
    'appId': appId,
    'appIdConfirmed': true,
    'errorMessage': null,
    'isConnected': authorizationReady,
    'hasCredentials': authorizationReady,
    'disconnectPending': false,
    'isDisconnecting': false,
  };

  @override
  Stream<String> get events => _events.stream;
  @override
  Stream<void> get disconnects => _disconnects.stream;

  @override
  Future<OwnerHandshake> attach() async {
    attachments++;
    return const OwnerHandshake(
      bootId: 'android-boot',
      connectionId: 'android-ui',
      filesPath: '/private/files',
      cachePath: '/private/cache',
    );
  }

  @override
  Future<String> exchange(String frame) => server.exchange('android-ui', frame);

  @override
  Future<void> detach() async {
    detachments++;
    await server.detach('android-ui');
  }

  Future<void> close() async {
    await server.close();
    await _events.close();
    await _disconnects.close();
  }
}
