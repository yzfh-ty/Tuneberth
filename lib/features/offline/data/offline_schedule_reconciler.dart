import 'dart:async';

import '../domain/offline_schedule_outbox.dart';

/// Drains a durable latest-state outbox without replaying user commands.
///
/// Delivery may repeat when a system registration acknowledgement is lost.
/// The scheduler must therefore replace snapshots idempotently, and the store
/// must never let an old acknowledgement clear a newer pending revision.
final class OfflineScheduleReconciler {
  OfflineScheduleReconciler({
    required this._store,
    required this._scheduler,
    this._readCurrentSchedule,
  });

  final OfflineScheduleStore _store;
  final OfflineDownloadScheduler _scheduler;
  final Future<OfflineScheduleSnapshot> Function()? _readCurrentSchedule;
  Future<void>? _running;
  Future<void>? _closing;
  int _wakeups = 0;
  bool _closed = false;
  bool _repairRequested = false;

  /// Concurrent callers share one flight. Errors are reported to those callers
  /// without retrying automatically; the durable outbox remains retryable.
  Future<void> reconcile() {
    if (_closed) {
      return Future.error(StateError('下载调度协调器已关闭'));
    }
    _wakeups++;
    final running = _running;
    if (running != null) return running;
    final completion = Completer<void>();
    final operation = completion.future;
    _running = operation;
    unawaited(_drain(completion));
    return operation;
  }

  /// Notify after a task/outbox commit. A wakeup received during the final empty
  /// read forces another read before the current flight is allowed to finish.
  Future<void> invalidate() => reconcile();

  /// Reinstalls acknowledged state if native storage or an OS registration was
  /// lost. This shares delivery's serialization and never fabricates an ACK.
  Future<void> repair() {
    if (_readCurrentSchedule == null || _closed) {
      return Future.error(StateError('下载调度修复当前不可用'));
    }
    _repairRequested = true;
    return reconcile();
  }

  Future<void> _drain(Completer<void> completion) async {
    try {
      while (true) {
        final observedWakeups = _wakeups;
        final snapshot = await _store.readPendingSchedule();
        if (snapshot == null) {
          if (_repairRequested) {
            _repairRequested = false;
            await _scheduler.replace(await _readCurrentSchedule!());
            continue;
          }
          if (observedWakeups != _wakeups) continue;
          // No await may separate the last wakeup check from clearing _running.
          // A later invalidation must either join this flight and force a read,
          // or observe idle and create the next flight itself.
          _running = null;
          completion.complete();
          return;
        }
        await _scheduler.replace(snapshot);
        await _store.acknowledgeSchedule(snapshot.revision);
      }
    } catch (error, stack) {
      _running = null;
      completion.completeError(error, stack);
    }
  }

  /// Stops accepting wakeups and waits for already accepted work. The store and
  /// platform scheduler remain owned by their caller and are never closed here.
  Future<void> close() {
    final closing = _closing;
    if (closing != null) return closing;
    _closed = true;
    return _closing = _running ?? Future.value();
  }
}
