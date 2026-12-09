import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/core/owner/owner_maintenance.dart';
import 'package:tuneberth/core/owner/owner_rpc.dart';

const _lease = BackupRestoreMaintenanceLease(
  bootId: 'owner',
  connectionId: 'host',
  generation: 1,
  token: '1111111111111111111111111111111111111111111111111111111111111111',
  nonce: 'shutdown',
);

final class _Rpc implements OwnerRpc {
  final calls = <String>[];
  Map<String, Object?> result = {
    'lease': _lease.toJson(),
    'status': {'recoveryRequired': true, 'persistentBlocked': false},
  };
  @override
  String get bootId => 'owner';
  @override
  bool get isClosed => false;
  @override
  Stream<OwnerRpcEvent> get events => const Stream.empty();
  @override
  void directive(String operation, Map<String, Object?> payload) =>
      throw StateError('Shutdown cannot use an account directive');
  @override
  Future<Map<String, Object?>> call(
    String operation,
    Map<String, Object?> payload, {
    void Function(Map<String, Object?>)? onProgress,
    bool Function()? isCancelled,
  }) async {
    calls.add(operation);
    expect(payload, {'lease': _lease.toJson()});
    return result;
  }
}

void main() {
  test(
    'retirement accepts a blocked shutdown ACK only for its exact lease',
    () async {
      final rpc = _Rpc();
      final client = OwnerMaintenanceClient(rpc: rpc);
      final confirmed = await client.retire(_lease);
      expect(confirmed.recoveryRequired, isTrue);
      expect(confirmed.persistentBlocked, isFalse);
      expect(rpc.calls, ['maintenance.retire']);
      rpc.result = {
        'lease': {..._lease.toJson(), 'nonce': 'different'},
        'status': {'recoveryRequired': true, 'persistentBlocked': false},
      };
      await expectLater(
        client.retire(_lease),
        throwsA(isA<OwnerProtocolException>()),
      );
      rpc.result = {'recoveryRequired': true, 'persistentBlocked': false};
      await expectLater(
        client.retire(_lease),
        throwsA(isA<OwnerProtocolException>()),
      );
    },
  );
}
