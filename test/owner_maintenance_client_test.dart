import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/core/owner/owner_client.dart';
import 'package:tuneberth/core/owner/owner_maintenance.dart';
import 'package:tuneberth/core/owner/owner_rpc.dart';
import 'package:tuneberth/core/owner/owner_wire.dart';

const _boot = 'maintenance-owner';
const _status = {'recoveryRequired': true, 'persistentBlocked': false};
const _lease = BackupRestoreMaintenanceLease(
  bootId: _boot,
  connectionId: 'host-ui',
  generation: 1,
  token: '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef',
  nonce: 'acquire-attempt',
);

final class _Rpc implements OwnerRpc {
  @override
  String bootId = _boot;
  @override
  bool isClosed = false;
  final calls = <(String, Map<String, Object?>)>[];
  Map<String, Object?> response = Map.of(_status);
  Object? failure;
  @override
  Stream<OwnerRpcEvent> get events => const Stream.empty();
  @override
  void directive(String operation, Map<String, Object?> payload) =>
      throw StateError('Maintenance must not use directives');
  @override
  Future<Map<String, Object?>> call(
    String operation,
    Map<String, Object?> payload, {
    void Function(Map<String, Object?> progress)? onProgress,
    bool Function()? isCancelled,
  }) async {
    calls.add((operation, payload));
    if (failure case final error?) throw error;
    return response;
  }
}

final class _Transport implements OwnerTransport {
  _Transport(
    Future<Map<String, Object?>> Function(
      String operation,
      Map<String, Object?> payload,
    )
    dispatch,
  ) {
    server = OwnerWireServer(
      bootId: _boot,
      dispatch: (operation, payload, _) => dispatch(operation, payload),
      sendEvent: (_, _) {},
    );
  }
  late final OwnerWireServer server;
  @override
  Stream<String> get events => const Stream.empty();
  @override
  Stream<void> get disconnects => const Stream.empty();
  @override
  Future<OwnerHandshake> attach() async => const OwnerHandshake(
    bootId: _boot,
    connectionId: 'host-ui',
    filesPath: '/files',
    cachePath: '/cache',
  );
  @override
  Future<String> exchange(String frame) => server.exchange('host-ui', frame);
  @override
  Future<void> detach() => server.detach('host-ui');
}

Future<void> _until(bool Function() predicate) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (!predicate()) {
    if (DateTime.now().isAfter(deadline)) fail('RPC did not enter');
    await Future<void>.delayed(const Duration(milliseconds: 2));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'typed controls encode exact requests and decode immutable values',
    () async {
      final rpc = _Rpc();
      final client = OwnerMaintenanceClient(rpc: rpc);
      final status = await client.status();
      expect(status.recoveryRequired, isTrue);
      expect(status.persistentBlocked, isFalse);
      final refresh = await client.refresh();
      expect(refresh.recoveryRequired, isTrue);
      rpc.response = _lease.toJson();
      final lease = await client.acquire(nonce: _lease.nonce);
      expect(lease, _lease);
      rpc.response = Map.of(_status);
      final released = await client.release(lease);
      expect(released.persistentBlocked, isFalse);
      expect(rpc.calls.map((call) => call.$1), [
        'maintenance.status',
        'maintenance.refresh',
        'maintenance.acquire',
        'maintenance.release',
      ]);
      expect(rpc.calls.map((call) => call.$2), [
        <String, Object?>{},
        <String, Object?>{},
        {'nonce': _lease.nonce},
        {'lease': _lease.toJson()},
      ]);
    },
  );

  for (final (label, malformed) in <(String, Map<String, Object?>)>[
    ('empty', {}),
    ('missing', {'recoveryRequired': true}),
    ('numeric bool', {'recoveryRequired': true, 'persistentBlocked': 1}),
    ('string bool', {'recoveryRequired': 'true', 'persistentBlocked': false}),
    ('extra capability', {..._status, 'token': 'must-not-be-status'}),
  ]) {
    test('status, refresh and release reject $label response', () async {
      final rpc = _Rpc()..response = malformed;
      final client = OwnerMaintenanceClient(rpc: rpc);
      await expectLater(
        client.status(),
        throwsA(isA<OwnerProtocolException>()),
      );
      await expectLater(
        client.refresh(),
        throwsA(isA<OwnerProtocolException>()),
      );
      await expectLater(
        client.release(_lease),
        throwsA(isA<OwnerProtocolException>()),
      );
    });
  }

  for (final (label, change) in <(String, Map<String, Object?>)>[
    ('extra field', {'unexpected': true}),
    ('other boot', {'bootId': 'other-owner'}),
    ('other nonce', {'nonce': 'unrelated-attempt'}),
    ('empty connection', {'connectionId': ''}),
    ('invalid token', {'token': 'not-a-capability'}),
    ('zero generation', {'generation': 0}),
    ('fractional generation', {'generation': 1.5}),
    ('overflow generation', {'generation': 0x8000000000000000}),
  ]) {
    test('acquire rejects $label without retrying its mutation', () async {
      final rpc = _Rpc()..response = {..._lease.toJson(), ...change};
      final client = OwnerMaintenanceClient(rpc: rpc);
      await expectLater(
        client.acquire(nonce: _lease.nonce),
        throwsA(isA<OwnerProtocolException>()),
      );
      expect(rpc.calls, hasLength(1));
    });
  }

  test('acquire rejects missing lease fields', () async {
    final rpc = _Rpc()..response = (_lease.toJson()..remove('token'));
    await expectLater(
      OwnerMaintenanceClient(rpc: rpc).acquire(nonce: _lease.nonce),
      throwsA(isA<OwnerProtocolException>()),
    );
  });

  test(
    'invalid nonce and invalid release capability cause zero RPCs',
    () async {
      final rpc = _Rpc();
      final client = OwnerMaintenanceClient(rpc: rpc);
      for (final nonce in ['', 'contains whitespace', 'a' * 129]) {
        await expectLater(
          client.acquire(nonce: nonce),
          throwsA(isA<OwnerProtocolException>()),
        );
      }
      const invalid = BackupRestoreMaintenanceLease(
        bootId: _boot,
        connectionId: 'ui',
        generation: 0,
        token: 'bad',
        nonce: 'valid-nonce',
      );
      await expectLater(
        client.release(invalid),
        throwsA(isA<OwnerProtocolException>()),
      );
      rpc.bootId = 'new-owner';
      await expectLater(
        client.release(_lease),
        throwsA(isA<OwnerProtocolException>()),
      );
      expect(rpc.calls, isEmpty);
    },
  );

  test(
    'lost acquire or release result is propagated without automatic replay',
    () async {
      final rpc = _Rpc()..failure = const OwnerUnavailableException();
      final client = OwnerMaintenanceClient(rpc: rpc);
      await expectLater(
        client.acquire(nonce: _lease.nonce),
        throwsA(isA<OwnerUnavailableException>()),
      );
      await expectLater(
        client.release(_lease),
        throwsA(isA<OwnerUnavailableException>()),
      );
      expect(rpc.calls.map((call) => call.$1), [
        'maintenance.acquire',
        'maintenance.release',
      ]);
    },
  );

  test(
    'maintenance bypasses a hung directive through explicit and regular calls',
    () async {
      final directiveEntered = Completer<void>();
      final release = Completer<void>();
      final operations = <String>[];
      final transport = _Transport((operation, payload) async {
        operations.add(operation);
        if (operation == 'gateway.register') {
          directiveEntered.complete();
          await release.future;
          return {};
        }
        return Map.of(_status);
      });
      final rpc = OwnerClient(transport: transport);
      addTearDown(() async {
        if (!release.isCompleted) release.complete();
        await rpc.close();
        await transport.server.close();
      });
      rpc.directive('gateway.register', {});
      await directiveEntered.future;
      expect(
        await rpc
            .callMaintenance('maintenance.status', {})
            .timeout(const Duration(seconds: 2)),
        _status,
      );
      expect(
        await rpc
            .call('maintenance.refresh', {})
            .timeout(const Duration(seconds: 2)),
        _status,
      );
      final typed = await OwnerMaintenanceClient(rpc: rpc)
          .status()
          .timeout(const Duration(seconds: 2));
      expect(typed.recoveryRequired, isTrue);
      expect(operations, [
        'gateway.register',
        'maintenance.status',
        'maintenance.refresh',
        'maintenance.status',
      ]);
      release.complete();
    },
  );

  test('failed directive continues fencing ordinary calls while maintenance passes', () async {
    final transport = _Transport((operation, _) async {
      if (operation == 'gateway.register') {
        throw const OwnerUnavailableException();
      }
      return Map.of(_status);
    });
    final rpc = OwnerClient(transport: transport);
    addTearDown(() async {
      await rpc.close();
      await transport.server.close();
    });
    final failed = rpc.events.firstWhere(
      (event) => event.kind == 'directiveFailed',
    );
    rpc.directive('gateway.register', {});
    await failed;
    await expectLater(
      rpc.call('ordinary.read', {}),
      throwsA(isA<OwnerUnavailableException>()),
    );
    expect(await rpc.callMaintenance('maintenance.status', {}), _status);
    expect(await rpc.call('maintenance.refresh', {}), _status);
  });

  test(
    'maintenance uses ordinary capacity and preserves both revocation slots',
    () async {
      final release = Completer<void>();
      final entered = <String>[];
      final transport = _Transport((operation, _) async {
        entered.add(operation);
        await release.future;
        return Map.of(_status);
      });
      final rpc = OwnerClient(transport: transport);
      addTearDown(() async {
        if (!release.isCompleted) release.complete();
        await rpc.close();
        await transport.server.close();
      });
      final ordinary = [
        for (var i = 0; i < 30; i++)
          rpc.call(i.isEven ? 'ordinary.held' : 'maintenance.status', {}),
      ];
      await _until(() => entered.length == 30);
      await expectLater(
        rpc.callMaintenance('maintenance.refresh', {}),
        throwsA(isA<OwnerUnavailableException>()),
      );
      await expectLater(
        rpc.call('maintenance.status', {}),
        throwsA(isA<OwnerUnavailableException>()),
      );
      expect(entered, hasLength(30));
      final revoke = [
        rpc.call('account.disconnect', {}),
        rpc.call('account.cancelAuthorizing', {}),
      ];
      await _until(() => entered.length == 32);
      expect(entered.skip(30), [
        'account.disconnect',
        'account.cancelAuthorizing',
      ]);
      await expectLater(
        rpc.call('account.disconnect', {}),
        throwsA(isA<OwnerUnavailableException>()),
      );
      release.complete();
      await Future.wait([...ordinary, ...revoke]);
    },
  );

  test(
    'explicit maintenance entry only permits its four whitelisted operations',
    () async {
      var dispatched = false;
      final transport = _Transport((_, _) async {
        dispatched = true;
        return {};
      });
      final rpc = OwnerClient(transport: transport);
      addTearDown(() async {
        await rpc.close();
        await transport.server.close();
      });
      for (final operation in [
        'account.disconnect',
        'gateway.register',
        'maintenance.unknown',
        'maintenance.acquire.extra',
      ]) {
        await expectLater(
          rpc.callMaintenance(operation, {}),
          throwsA(isA<OwnerProtocolException>()),
        );
      }
      expect(dispatched, isFalse);
    },
  );
}
