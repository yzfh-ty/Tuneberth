import '../storage/music_database_restore.dart';
import 'owner_model_codec.dart';
import 'owner_rpc.dart';

export '../storage/music_database_restore.dart'
    show BackupRestoreMaintenanceLease;

/// A safe maintenance projection. Another connection's capability is never
/// part of status: acquiring it requires an explicitly identified request.
final class OwnerMaintenanceStatus {
  const OwnerMaintenanceStatus({
    required this.recoveryRequired,
    required this.persistentBlocked,
  });

  final bool recoveryRequired;
  final bool persistentBlocked;

  static OwnerMaintenanceStatus _decode(Map<String, Object?> value) {
    OwnerModelCodec.fields(value, const {
      'recoveryRequired',
      'persistentBlocked',
    });
    return OwnerMaintenanceStatus(
      recoveryRequired: OwnerModelCodec.boolean(value, 'recoveryRequired'),
      persistentBlocked: OwnerModelCodec.boolean(value, 'persistentBlocked'),
    );
  }
}

/// Typed controls for a host-owned connection that outlives a rebuilt UI graph.
/// The native/runtime boundary validates connection ownership. No call here
/// retries a mutation or guesses that a missing acknowledgement means failure.
final class OwnerMaintenanceClient {
  OwnerMaintenanceClient({required this._rpc});

  final OwnerRpc _rpc;

  Future<OwnerMaintenanceStatus> status() async =>
      OwnerMaintenanceStatus._decode(
        await _rpc.call('maintenance.status', const {}),
      );

  Future<OwnerMaintenanceStatus> refresh() async =>
      OwnerMaintenanceStatus._decode(
        await _rpc.call('maintenance.refresh', const {}),
      );

  Future<BackupRestoreMaintenanceLease> acquire({required String nonce}) async {
    if (!RegExp(r'^[A-Za-z0-9_.:-]{1,128}$').hasMatch(nonce)) {
      throw const OwnerProtocolException();
    }
    final value = await _rpc.call('maintenance.acquire', {'nonce': nonce});
    final BackupRestoreMaintenanceLease lease;
    try {
      lease = BackupRestoreMaintenanceLease.fromJson(value);
    } on BackupRestoreException {
      throw const OwnerProtocolException();
    }
    if (lease.bootId != _rpc.bootId || lease.nonce != nonce) {
      throw const OwnerProtocolException();
    }
    return lease;
  }

  Future<OwnerMaintenanceStatus> release(
    BackupRestoreMaintenanceLease lease,
  ) async {
    try {
      lease.validate();
    } on BackupRestoreException {
      throw const OwnerProtocolException();
    }
    final rpc = _rpc;
    if (rpc is OwnerRpcReady) await (rpc as OwnerRpcReady).ensureConnected();
    if (lease.bootId != rpc.bootId) throw const OwnerProtocolException();
    return OwnerMaintenanceStatus._decode(
      await rpc.call('maintenance.release', {'lease': lease.toJson()}),
    );
  }

  /// Exact shutdown retirement releases the SQL capability while the Owner
  /// remains terminally fenced. Its returned lease proves this acknowledgement
  /// belongs to this request; recoveryRequired may deliberately remain true.
  Future<OwnerMaintenanceStatus> retire(
    BackupRestoreMaintenanceLease lease,
  ) async {
    lease.validate();
    final rpc = _rpc;
    if (rpc is OwnerRpcReady) await (rpc as OwnerRpcReady).ensureConnected();
    if (lease.bootId != rpc.bootId) throw const OwnerProtocolException();
    final response = await rpc.call('maintenance.retire', {
      'lease': lease.toJson(),
    });
    OwnerModelCodec.fields(response, {'lease', 'status'});
    final confirmed = BackupRestoreMaintenanceLease.fromJson(response['lease']);
    if (confirmed != lease) throw const OwnerProtocolException();
    return OwnerMaintenanceStatus._decode(
      OwnerModelCodec.object(response['status']),
    );
  }
}
