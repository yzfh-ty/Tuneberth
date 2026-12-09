import 'dart:async';

import 'package:flutter/foundation.dart';

import '../core/backup/backup_archive.dart';
import '../core/backup/backup_restore_service.dart';
import '../features/offline/domain/android_offline_storage.dart';
import '../features/offline/domain/offline_media_store.dart';
import '../features/offline/data/android_saf_offline_store_picker.dart';
import 'app_dependencies.dart';
import 'app_graph_environment.dart';
import 'app_process_services.dart';
import 'app_restore_attempt.dart';

typedef AppGraphFactory = Future<AppDependencies> Function(
  AppProcessServices process,
);

enum AppRuntimePhase {
  starting,
  ready,
  preparingRestore,
  awaitingRestoreConfirmation,
  restoring,
  restoreFailed,
  applyingDeviceStorage,
  deviceStorageFailed,
  closing,
  closed,
}

enum _RestoreCommand { prepare, confirm, cancel }

final class _PendingFileAssignment {
  const _PendingFileAssignment(this.assign, this.reject);

  final void Function(AppDependencies) assign;
  final void Function(Object, StackTrace) reject;
}

/// Stable process entry point for graph replacement, external requests and
/// final shutdown. Desktop election and native media belong to the process.
final class AppRuntimeHost extends ChangeNotifier {
  AppRuntimeHost({
    required this.process,
    AppGraphFactory? createGraph,
    this.environment = const AppGraphEnvironment(),
    this._activateWindow,
    List<String> initialAudioPaths = const [],
  }) : _createGraph =
           createGraph ??
           ((process) => AppDependencies.createLive(
             process: process,
             environment: environment,
           )),
       _initialPaths = List.unmodifiable(initialAudioPaths) {
    process.attachDesktop(openExternalFiles);
  }

  final AppProcessServices process;
  final AppGraphEnvironment environment;
  final AppGraphFactory _createGraph;
  final Future<void> Function()? _activateWindow;
  final List<String> _initialPaths;
  final _acceptedFiles = <Future<void>>{};
  final _waitingAssignments = <_PendingFileAssignment>[];
  Future<void> _fileTail = Future.value();
  Future<void>? _starting;
  Future<void>? _closing;
  Future<Object>? _restoreOperation;
  _RestoreCommand? _runningRestoreCommand;
  _RestoreCommand? _lastRestoreCommand;
  AppRestoreAttempt? _restore;
  AppRestoreAttempt? _deviceAttempt;
  Future<void> Function(BackupRestoreMaintenanceLease)? _deviceAction;
  Future<void> Function(BackupRestoreMaintenanceLease)? _deviceReauthorize;
  AndroidSafOfflineStorePicker? _devicePicker;
  Future<AppDependencies>? _deviceOperation;
  Object? _deviceFailure;
  bool _deviceActionApplied = false;
  AppDependencies? _current;
  AppDependencies? _retiringGraph;
  Object? _restoreFailure;
  Object? _startupFailure;
  Object? _closeFailure;
  StackTrace? _startupFailureStack;
  AppRuntimePhase _phase = AppRuntimePhase.starting;
  int _generation = 0;
  bool _oldRetired = false;
  bool _closingAdmission = false;
  bool _readyForUse = false;
  bool _publishing = false;
  bool _closed = false;

  AppRuntimePhase get phase => _phase;
  int get generation => _generation;
  bool get isReady => !_closingAdmission && _readyForUse && _current != null;
  bool get hasPendingRestore => _restore != null && !_readyForUse;
  bool get canCancelRestore =>
      !_closingAdmission &&
      hasPendingRestore &&
      _restoreOperation == null &&
      _restore!.canCancel;
  BackupRestorePreview? get restorePreview => _restore?.preview;
  BackupRestoreReceipt? get restoreReceipt => _restore?.receipt;
  Object? get restoreFailure => _restoreFailure;
  Object? get closeFailure => _closeFailure;
  Object? get deviceStorageFailure => _deviceFailure;
  bool get hasPendingDeviceStorage => _deviceAttempt != null && !_readyForUse;
  bool get canReauthorizeDeviceStorage =>
      hasPendingDeviceStorage &&
      _oldRetired &&
      !_deviceActionApplied &&
      _deviceReauthorize != null &&
      _deviceOperation == null &&
      !_closingAdmission;

  AppDependencies get current {
    if (!isReady) throw StateError('播放器运行图尚不可用');
    return _current!;
  }

  Future<void> start() {
    if (_closingAdmission) return Future.error(StateError('播放器正在关闭'));
    final existing = _starting;
    if (existing != null) return existing;
    final completion = Completer<void>();
    _starting = completion.future;
    completion.future.ignore();
    unawaited(() async {
      try {
        await _start();
        completion.complete();
      } catch (error, stack) {
        completion.completeError(error, stack);
      }
    }());
    return completion.future;
  }

  Future<void> _start() async {
    try {
      final graph = await _createGraph(process);
      _current = graph;
      if (_closingAdmission) throw StateError('播放器启动已被关闭');
      await graph.audioFiles.initialize(initialPaths: _initialPaths);
      if (_closingAdmission) throw StateError('播放器启动已被关闭');
      await _publish(graph);
    } catch (error, stack) {
      _startupFailure = error;
      _startupFailureStack = stack;
      _rejectWaitingFiles(error, stack);
      rethrow;
    }
  }

  /// Decode before retiring anything. After acceptance, only an explicitly
  /// confirmed restore or a freshly built cancellation graph can become ready.
  Future<BackupRestorePreview> prepareRestore(Uint8List bytes) {
    try {
      if (!isReady || _publishing || _restoreOperation != null) {
        throw StateError('请等待播放器就绪后再恢复备份');
      }
      final archive = const BackupArchiveCodec().decode(bytes);
      final attempt = AppRestoreAttempt(
        process: process,
        archive: archive,
        environment: environment,
      );
      _retiringGraph = _current;
      _oldRetired = false;
      _readyForUse = false;
      _restore = attempt;
      return _runRestore<BackupRestorePreview>(
        _RestoreCommand.prepare,
        _prepareRestore,
      );
    } catch (error, stack) {
      return Future.error(error, stack);
    }
  }

  Future<BackupRestorePreview> _prepareRestore() async {
    await _retireOldGraph();
    _checkRestoring();
    return _restore!.prepare();
  }

  /// A device migration retires the complete old graph before using an exact
  /// maintenance capability. It rebuilds current durable data, never imports
  /// a backup or revives the retired controllers. Accepted external requests
  /// retain the existing FIFO and are assigned to the next published graph.
  Future<AppDependencies> applyDeviceStorage(
    Future<void> Function(BackupRestoreMaintenanceLease lease) action, {
    Future<void> Function(BackupRestoreMaintenanceLease lease)? reauthorize,
  }) {
    if (!isReady ||
        _publishing ||
        _restoreOperation != null ||
        _deviceOperation != null ||
        (_deviceAttempt != null && !_readyForUse)) {
      return Future.error(StateError('播放器暂时不能迁移离线目录'));
    }
    _retiringGraph = _current;
    _oldRetired = false;
    _readyForUse = false;
    _deviceAction = action;
    _deviceReauthorize = reauthorize;
    _deviceActionApplied = false;
    _deviceFailure = null;
    _deviceAttempt = AppRestoreAttempt.maintenance(
      process: process,
      environment: environment,
    );
    return _runDeviceStorage();
  }

  Future<AppDependencies> retryDeviceStorage() {
    if (_deviceAttempt == null || _readyForUse || _closingAdmission) {
      return Future.error(StateError('没有待重试的离线目录迁移'));
    }
    return _runDeviceStorage();
  }

  Future<void> applyAndroidOfflineStorage(
    AndroidOfflineStorageSnapshot expected,
    String planId,
  ) async {
    final plan = expected.pending;
    if (plan == null || plan.id != planId) {
      throw StateError('离线目录计划已变化，请刷新后重试');
    }
    final stores = <String, OfflineNativeStore>{
      if (plan.source?.nativeStore != null)
        plan.source!.storeId: plan.source!.nativeStore!,
      if (plan.target?.nativeStore != null)
        plan.target!.storeId: plan.target!.nativeStore!,
    };
    await applyDeviceStorage(
      (lease) async {
        final owner = await process.ensureOwnerMaintenance();
        await owner.applyStorage(
          expected: expected,
          planId: planId,
          lease: lease,
        );
      },
      reauthorize: stores.isEmpty
          ? null
          : (lease) async {
              await _devicePicker?.close();
              final picker = AndroidSafOfflineStorePicker();
              _devicePicker = picker;
              try {
                final renewed = <OfflineNativeStore>[];
                for (final store in stores.values) {
                  if (_closingAdmission) throw StateError('播放器正在退出');
                  final selected = await picker.renew(store);
                  if (selected == null) throw StateError('已取消目录重新授权');
                  renewed.add(selected);
                }
                if (_closingAdmission) throw StateError('播放器正在退出');
                final owner = await process.ensureOwnerMaintenance();
                await owner.reauthorizeStorage(
                  expected: expected,
                  planId: planId,
                  lease: lease,
                  renewedStores: renewed,
                );
              } finally {
                await picker.close();
                if (identical(_devicePicker, picker)) _devicePicker = null;
              }
            },
    );
  }

  Future<AppDependencies> reauthorizeDeviceStorage() {
    if (!canReauthorizeDeviceStorage) {
      return Future.error(StateError('当前阶段不能重新授权离线目录'));
    }
    return _runDeviceStorage(reauthorize: true);
  }

  Future<AppDependencies> _runDeviceStorage({bool reauthorize = false}) {
    final existing = _deviceOperation;
    if (existing != null) return existing;
    final completion = Completer<AppDependencies>();
    _deviceOperation = completion.future;
    completion.future.ignore();
    _deviceFailure = null;
    _phase = AppRuntimePhase.applyingDeviceStorage;
    unawaited(() async {
      try {
        await _retireOldGraph();
        if (_closingAdmission) throw StateError('播放器正在退出');
        if (reauthorize) {
          await _deviceAttempt!.withMaintenanceLease(_deviceReauthorize!);
        }
        if (!_deviceActionApplied) {
          await _deviceAttempt!.withMaintenanceLease(_deviceAction!);
          _deviceActionApplied = true;
        }
        if (_closingAdmission) throw StateError('播放器正在退出');
        final graph = await _deviceAttempt!.cancel();
        _current = graph;
        if (_closingAdmission) throw StateError('播放器正在退出');
        await graph.audioFiles.initialize();
        if (_closingAdmission) throw StateError('播放器正在退出');
        _retiringGraph = null;
        await _publish(graph);
        _deviceAttempt = null;
        _deviceAction = null;
        _deviceReauthorize = null;
        completion.complete(graph);
      } catch (error, stack) {
        _deviceFailure = error;
        if (!_closingAdmission) _phase = AppRuntimePhase.deviceStorageFailed;
        completion.completeError(error, stack);
      } finally {
        _deviceOperation = null;
        if (!_closingAdmission) notifyListeners();
      }
    }());
    // _retireOldGraph() has already synchronously fenced the old graph.
    if (!_closingAdmission) notifyListeners();
    return completion.future;
  }

  Future<void> _retireOldGraph() async {
    if (_oldRetired) return;
    // Invocation fences public graph commands synchronously. External requests
    // already assigned to it reserved their continuations at host admission.
    await _retiringGraph!.retireForRestore();
    _oldRetired = true;
  }

  Future<AppDependencies> confirmRestore() => _finishRestore(cancel: false);
  Future<AppDependencies> cancelRestore() => _finishRestore(cancel: true);

  Future<AppDependencies> _finishRestore({required bool cancel}) {
    final attempt = _restore;
    if (attempt != null &&
        (cancel
            ? !attempt.canCancel && !attempt.isCancellation
            : attempt.isCancellation || attempt.preview == null)) {
      return Future.error(StateError('当前恢复阶段不能接受此操作'));
    }
    return _runRestore<AppDependencies>(
      cancel ? _RestoreCommand.cancel : _RestoreCommand.confirm,
      () async {
        await _retireOldGraph();
        _checkRestoring();
        final graph = await (cancel ? _restore!.cancel() : _restore!.confirm());
        // Keep ownership even when close arrived while activation was pending.
        _current = graph;
        _checkRestoring();
        await graph.audioFiles.initialize();
        _checkRestoring();
        _retiringGraph = null;
        await _publish(graph);
        return graph;
      },
    );
  }

  /// Retry the exact last stage, retaining its lease, receipt and candidate.
  /// A stale final preview requires confirmRestore again, not an implicit apply.
  Future<Object> retryRestore() {
    switch (_lastRestoreCommand) {
      case _RestoreCommand.prepare:
        return _runRestore<BackupRestorePreview>(
          _RestoreCommand.prepare,
          _prepareRestore,
        );
      case _RestoreCommand.confirm:
        return confirmRestore();
      case _RestoreCommand.cancel:
        return cancelRestore();
      case null:
        return Future.error(StateError('没有待重试的恢复事务'));
    }
  }

  void _checkRestoring() {
    if (_closingAdmission) throw StateError('播放器恢复已被关闭');
    if (_restore == null || _readyForUse) throw StateError('没有待处理的恢复事务');
  }

  Future<T> _runRestore<T extends Object>(
    _RestoreCommand command,
    Future<T> Function() operation,
  ) {
    try {
      _checkRestoring();
      final existing = _restoreOperation;
      if (existing != null) {
        if (_runningRestoreCommand == command) return existing as Future<T>;
        throw StateError('请等待当前恢复操作完成');
      }
    } catch (error, stack) {
      return Future.error(error, stack);
    }
    final completion = Completer<T>();
    _restoreOperation = completion.future;
    completion.future.ignore();
    _runningRestoreCommand = command;
    _lastRestoreCommand = command;
    _restoreFailure = null;
    _phase = command == _RestoreCommand.prepare
        ? AppRuntimePhase.preparingRestore
        : AppRuntimePhase.restoring;
    unawaited(() async {
      try {
        final value = await operation();
        if (command == _RestoreCommand.prepare && !_closingAdmission) {
          _phase = AppRuntimePhase.awaitingRestoreConfirmation;
        }
        completion.complete(value);
      } catch (error, stack) {
        _restoreFailure = error;
        if (!_closingAdmission) {
          if (_restore!.phase == AppRestoreAttemptPhase.awaitingConfirmation &&
              _restore!.canCancel) {
            _phase = AppRuntimePhase.awaitingRestoreConfirmation;
            _lastRestoreCommand = _RestoreCommand.prepare;
          } else {
            _phase = AppRuntimePhase.restoreFailed;
          }
        }
        completion.completeError(error, stack);
      } finally {
        _restoreOperation = null;
        _runningRestoreCommand = null;
        if (!_closingAdmission) notifyListeners();
      }
    }());
    // operation() runs first so the old graph is fenced before listeners can
    // reenter from this state notification. The future is already registered.
    if (!_closingAdmission) notifyListeners();
    return completion.future;
  }

  Future<void> _publish(AppDependencies graph) async {
    _publishing = true;
    _current = graph;
    try {
      // Reserve the complete arrival FIFO before publishing readiness. A graph
      // busy callback can admit another request while this pump is running;
      // it appends here instead of leapfrogging an earlier waiting request.
      while (_waitingAssignments.isNotEmpty && !_closingAdmission) {
        _waitingAssignments.removeAt(0).assign(graph);
      }
      if (_closingAdmission) throw StateError('播放器发布已被关闭');
      _readyForUse = true;
      _phase = AppRuntimePhase.ready;
      _generation++;
    } finally {
      _publishing = false;
    }
    notifyListeners();
    if (_closingAdmission) throw StateError('播放器发布已被关闭');
  }

  Future<void> openExternalFiles(List<String> paths) {
    if (_closingAdmission || _acceptedFiles.length >= 32) {
      return Future.error(StateError('播放器暂时无法接收音频文件'));
    }
    if (_startupFailure != null) {
      return Future.error(_startupFailure!, _startupFailureStack);
    }
    final selected = List<String>.unmodifiable(paths);
    final completion = Completer<void>();
    final settled = Completer<void>();
    final previous = _fileTail;
    // Register before any graph callback can reenter restore or close.
    completion.future.ignore();
    _acceptedFiles.add(settled.future);
    _fileTail = completion.future.catchError((Object _) {});
    Future<void> focus() async {
      await previous;
      try {
        await _activateWindow?.call();
      } catch (_) {
        // Desktop focus policy does not revoke a received request.
      }
    }

    void settle() {
      _acceptedFiles.remove(settled.future);
      settled.complete();
    }

    void reject(Object error, StackTrace stack) {
      completion.completeError(error, stack);
      settle();
    }

    void assign(AppDependencies graph) {
      Future<void> operation;
      try {
        operation = graph.audioFiles.dispatchExternalPaths(
          selected,
          beforeOpen: focus,
        );
      } catch (error, stack) {
        reject(error, stack);
        return;
      }
      unawaited(
        operation.then<void>((_) {
          completion.complete();
          settle();
        }, onError: reject),
      );
    }

    if (isReady && !_publishing) {
      assign(_current!);
    } else {
      // Waiters belong to the next publication. Failed restore stages retain
      // this FIFO; final close rejects it before the desktop handler drain.
      _waitingAssignments.add(_PendingFileAssignment(assign, reject));
    }
    return completion.future;
  }

  void _rejectWaitingFiles(Object error, StackTrace stack) {
    final waiting = _waitingAssignments.toList();
    _waitingAssignments.clear();
    for (final request in waiting) {
      request.reject(error, stack);
    }
  }

  Future<void> close() {
    final existing = _closing;
    if (existing != null) return existing;
    if (_closed) return Future.value();
    _closingAdmission = true;
    _closeFailure = null;
    _readyForUse = false;
    _phase = AppRuntimePhase.closing;
    // Desktop inbox shutdown drains its handler. Reject generation waiters
    // before that drain or they could wait forever for a restore confirmation.
    _rejectWaitingFiles(StateError('播放器运行已被关闭'), StackTrace.current);
    final completion = Completer<void>();
    _closing = completion.future;
    completion.future.ignore();
    notifyListeners();
    unawaited(() async {
      try {
        await _close();
        completion.complete();
      } catch (error, stack) {
        if (identical(_closing, completion.future)) _closing = null;
        _closeFailure = error;
        if (!_closed) notifyListeners();
        completion.completeError(error, stack);
      }
    }());
    return completion.future;
  }

  Future<void> _close() async {
    await process.stopDesktopRequests();
    await _starting?.catchError((Object _) {});
    await _restoreOperation?.then<void>((_) {}, onError: (Object _) {});
    await _devicePicker?.close();
    await _deviceOperation?.then<void>((_) {}, onError: (Object _) {});
    await Future.wait(_acceptedFiles.toList());
    await _restore?.close();
    await _deviceAttempt?.close();
    // Unconfirmed native disposal retains process services and the election
    // lock. Retrying shutdown must confirm the exact graph before proceeding.
    final graph = _current;
    try {
      await graph?.dispose();
    } catch (_) {
      if (!(graph?.hasReleasedGraphResources ?? false)) rethrow;
    }
    await process.close();
    _closed = true;
    _phase = AppRuntimePhase.closed;
    notifyListeners();
    super.dispose();
  }
}
