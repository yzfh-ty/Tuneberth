import 'dart:async';
import 'dart:convert';
import 'dart:math';

import '../../features/offline/data/android_offline_storage_coordinator.dart';
import '../../features/offline/domain/android_offline_storage.dart';
import '../../features/offline/domain/offline_media_store.dart';
import '../storage/music_database_restore.dart';
import 'owner_model_codec.dart';
import 'owner_rpc.dart';

/// Device controls share the Owner transport, but never account authority.
final class OwnerStorageClient {
  OwnerStorageClient({required this.rpc}) {
    _subscription = rpc.events.listen(
      (event) {
        if (_closed) return;
        if (const {
          'storage',
          'connected',
          'maintenance',
        }.contains(event.kind)) {
          _invalidations.add(null);
        } else if (const {
          'disconnected',
          'closed',
          'unavailable',
        }.contains(event.kind)) {
          _invalidations.addError(const OwnerUnavailableException());
        }
      },
      onError: (Object _) {
        if (!_closed) {
          _invalidations.addError(const OwnerUnavailableException());
        }
      },
    );
  }
  final OwnerRpc rpc;
  late final StreamSubscription<OwnerRpcEvent> _subscription;
  final _invalidations = StreamController<void>.broadcast();
  final _pending = <Future<void>>{};
  final _prefix = List.generate(
    16,
    (_) => Random.secure().nextInt(256),
  ).map((v) => v.toRadixString(16).padLeft(2, '0')).join();
  int _counter = 0;
  bool _closed = false;
  Future<void>? _closing;
  Stream<void> get invalidations => _invalidations.stream;

  Future<T> _accepted<T>(Future<T> Function() action) {
    if (_closed || rpc.isClosed) {
      return Future.error(const OwnerUnavailableException());
    }
    final settled = Completer<void>();
    _pending.add(settled.future);
    return Future<T>.sync(action).whenComplete(() {
      _pending.remove(settled.future);
      settled.complete();
    });
  }

  Future<AndroidOfflineStorageSnapshot> _call(
    String operation,
    Map<String, Object?> payload, {
    String? expectedBoot,
  }) async {
    final connection = rpc;
    if (connection is OwnerRpcReady) {
      await (connection as OwnerRpcReady).ensureConnected();
    }
    if (connection.isClosed ||
        (expectedBoot != null && connection.bootId != expectedBoot)) {
      throw const OwnerUnavailableException();
    }
    final boot = connection.bootId;
    final result = await connection.call(operation, payload);
    final snapshot = AndroidOfflineStorageSnapshot.fromJson(result);
    if (connection.isClosed ||
        connection.bootId != boot ||
        snapshot.bootId != boot) {
      throw const OwnerUnavailableException();
    }
    return snapshot;
  }

  Future<AndroidOfflineStorageSnapshot> snapshot({bool refresh = false}) =>
      _accepted(
        () => _call(refresh ? 'storage.refresh' : 'storage.snapshot', const {}),
      );

  Map<String, Object?> _command(AndroidOfflineStorageSnapshot expected) => {
    'commandId': 'storage:$_prefix:${++_counter}',
    'bootId': expected.bootId,
    'expectedRevision': expected.revision,
    'expectedGeneration': expected.storageGeneration,
  };

  Future<AndroidOfflineStorageSnapshot> plan({
    required AndroidOfflineStorageSnapshot expected,
    required OfflineNativeStore? targetStore,
  }) => _accepted(
    () => _call('storage.plan', {
      ..._command(expected),
      'targetStore': targetStore?.toJson(),
    }, expectedBoot: expected.bootId),
  );

  Future<AndroidOfflineStorageSnapshot> cancel({
    required AndroidOfflineStorageSnapshot expected,
    required String planId,
  }) => _accepted(
    () => _call('storage.cancel', {
      ..._command(expected),
      'planId': planId,
    }, expectedBoot: expected.bootId),
  );

  Future<AndroidOfflineStorageSnapshot> apply({
    required AndroidOfflineStorageSnapshot expected,
    required String planId,
    required BackupRestoreMaintenanceLease lease,
  }) => _accepted(
    () => _call('storage.apply', {
      ..._command(expected),
      'planId': planId,
      'lease': lease.toJson(),
    }, expectedBoot: expected.bootId),
  );

  Future<AndroidOfflineStorageSnapshot> reauthorize({
    required AndroidOfflineStorageSnapshot expected,
    required String planId,
    required BackupRestoreMaintenanceLease lease,
    required List<OfflineNativeStore> renewedStores,
  }) => _accepted(
    () => _call('storage.reauthorize', {
      ..._command(expected),
      'planId': planId,
      'lease': lease.toJson(),
      'renewedStores': renewedStores.map((value) => value.toJson()).toList(),
    }, expectedBoot: expected.bootId),
  );

  Future<void> close() {
    final existing = _closing;
    if (existing != null) return existing;
    _closed = true;
    return _closing = () async {
      await Future.wait(_pending.toList());
      await _subscription.cancel();
      await _invalidations.close();
    }();
  }
}

typedef OwnerStorageMaintenanceApply =
    Future<AndroidOfflineStorageSnapshot> Function(
      AndroidOfflineStoragePlan plan,
      int expectedRevision,
      int expectedGeneration,
      BackupRestoreMaintenanceLease lease,
      OwnerCallContext context,
    );

typedef OwnerStorageMaintenanceReauthorize =
    Future<AndroidOfflineStorageSnapshot> Function(
      AndroidOfflineStoragePlan plan,
      int expectedRevision,
      int expectedGeneration,
      List<OfflineNativeStore> renewedStores,
      BackupRestoreMaintenanceLease lease,
      OwnerCallContext context,
    );

/// Strict device handler with an in-connection duplicate ledger. Mutations are
/// never automatically replayed after a lost reply or a replaced Owner boot.
final class OwnerStorageHandler implements OwnerRpcHandler {
  OwnerStorageHandler({
    required this.coordinator,
    required this.applyMaintenance,
    required this.emit,
    this.reauthorizeMaintenance,
  });
  final AndroidOfflineStorageCoordinator coordinator;
  final OwnerStorageMaintenanceApply applyMaintenance;
  final void Function(OwnerRpcEvent) emit;
  final OwnerStorageMaintenanceReauthorize? reauthorizeMaintenance;
  final _commands = <String, Map<String, _Command>>{};
  final _retired = <String, Map<String, int>>{};
  bool _closed = false;

  @override
  bool accepts(String operation) => const {
    'storage.snapshot',
    'storage.refresh',
    'storage.plan',
    'storage.cancel',
    'storage.apply',
    'storage.reauthorize',
  }.contains(operation);

  @override
  Future<Map<String, Object?>> handle(
    String operation,
    Map<String, Object?> payload,
    OwnerCallContext context,
  ) {
    if (_closed) return Future.error(const OwnerUnavailableException());
    if (operation == 'storage.snapshot' || operation == 'storage.refresh') {
      if (payload.isNotEmpty) {
        return Future.error(const OwnerProtocolException());
      }
      return Future<Map<String, Object?>>.sync(() async {
        if (operation == 'storage.refresh') await coordinator.refresh();
        return coordinator.snapshot.toJson();
      });
    }
    try {
      OwnerModelCodec.fields(payload, {
        'commandId',
        'bootId',
        'expectedRevision',
        'expectedGeneration',
        if (operation == 'storage.plan') 'targetStore' else 'planId',
        if (operation == 'storage.apply' || operation == 'storage.reauthorize')
          'lease',
        if (operation == 'storage.reauthorize') 'renewedStores',
      });
      final commandId = OwnerModelCodec.text(
        payload,
        'commandId',
        maxLength: 128,
      );
      final boot = OwnerModelCodec.text(payload, 'bootId', maxLength: 128);
      if (boot != coordinator.bootId || context.isCancelled()) {
        throw const OwnerUnavailableException();
      }
      final revision = OwnerModelCodec.integer(
        payload,
        'expectedRevision',
        min: 1,
      );
      final generation = OwnerModelCodec.integer(
        payload,
        'expectedGeneration',
        min: 1,
      );
      final canonical = jsonEncode(payload);
      final ledger = _commands.putIfAbsent(context.connectionId, () => {});
      var record = ledger[commandId];
      if (record != null) {
        if (record.canonical != canonical) throw const OwnerProtocolException();
        return record.future;
      }
      final counter = _counterIdentity(commandId);
      final retired = _retired.putIfAbsent(context.connectionId, () => {});
      if (counter == null || counter.$2 <= (retired[counter.$1] ?? 0)) {
        throw const OwnerProtocolException();
      }
      while (ledger.length >= 256) {
        final expired = ledger.entries
            .where((v) => v.value.finished)
            .firstOrNull;
        if (expired == null) throw const OwnerUnavailableException();
        final identity = _counterIdentity(expired.key)!;
        if (!retired.containsKey(identity.$1) && retired.length >= 32) {
          throw const OwnerUnavailableException();
        }
        retired[identity.$1] = max(retired[identity.$1] ?? 0, identity.$2);
        ledger.remove(expired.key);
      }
      final completion = Completer<Map<String, Object?>>();
      record = _Command(canonical, completion.future);
      ledger[commandId] = record;
      final accepted = record;
      unawaited(() async {
        try {
          final AndroidOfflineStorageSnapshot result;
          switch (operation) {
            case 'storage.plan':
              final target = payload['targetStore'] == null
                  ? null
                  : OfflineNativeStore.fromJson(payload['targetStore']);
              result = await coordinator.plan(
                expectedRevision: revision,
                expectedGeneration: generation,
                targetStore: target,
              );
            case 'storage.cancel':
              result = await coordinator.cancel(
                expectedRevision: revision,
                expectedGeneration: generation,
                planId: OwnerModelCodec.text(payload, 'planId', maxLength: 32),
              );
            case 'storage.apply':
            case 'storage.reauthorize':
              final planId = OwnerModelCodec.text(
                payload,
                'planId',
                maxLength: 32,
              );
              final plan = coordinator.pendingPlan;
              if (plan == null || plan.id != planId) {
                throw const OwnerProtocolException();
              }
              final lease = BackupRestoreMaintenanceLease.fromJson(
                payload['lease'],
              );
              if (lease.bootId != boot ||
                  lease.connectionId != context.connectionId) {
                throw const OwnerProtocolException();
              }
              if (operation == 'storage.reauthorize') {
                final callback = reauthorizeMaintenance;
                final rawStores = OwnerModelCodec.list(
                  payload['renewedStores'],
                );
                if (callback == null ||
                    rawStores.isEmpty ||
                    rawStores.length > 2) {
                  throw const OwnerProtocolException();
                }
                result = await callback(
                  plan,
                  revision,
                  generation,
                  rawStores.map(OfflineNativeStore.fromJson).toList(),
                  lease,
                  context,
                );
              } else {
                result = await applyMaintenance(
                  plan,
                  revision,
                  generation,
                  lease,
                  context,
                );
              }
            default:
              throw const OwnerProtocolException();
          }
          emit(const OwnerRpcEvent('storage', {}));
          completion.complete(result.toJson());
        } catch (error, stack) {
          emit(const OwnerRpcEvent('storage', {}));
          completion.completeError(error, stack);
        } finally {
          accepted.finished = true;
        }
      }());
      return completion.future;
    } catch (error, stack) {
      return Future.error(error, stack);
    }
  }

  void detach(String connectionId) {
    _commands.remove(connectionId);
    _retired.remove(connectionId);
  }

  void close() {
    _closed = true;
    _commands.clear();
    _retired.clear();
  }
}

final class _Command {
  _Command(this.canonical, this.future);
  final String canonical;
  final Future<Map<String, Object?>> future;
  bool finished = false;
}

(String, int)? _counterIdentity(String value) {
  final split = value.lastIndexOf(':');
  if (split <= 0 || split == value.length - 1) return null;
  final prefix = value.substring(0, split);
  final counter = int.tryParse(value.substring(split + 1));
  if (!RegExp(r'^storage:[a-f0-9]{32}$').hasMatch(prefix) ||
      counter == null ||
      counter <= 0 ||
      counter > OwnerModelCodec.maximumInteger) {
    return null;
  }
  return (prefix, counter);
}
