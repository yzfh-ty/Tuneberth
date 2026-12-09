import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';

import '../core/backup/backup_archive.dart';
import '../core/backup/backup_restore_service.dart';
import '../core/storage/app_preferences.dart';
import '../core/storage/music_database.dart';
import 'app_dependencies.dart';
import 'app_graph_environment.dart';
import 'app_owner_maintenance.dart';
import 'app_process_services.dart';
import 'prepared_app_graph.dart';

enum AppRestoreAttemptPhase {
  preparing,
  awaitingConfirmation,
  applying,
  preparingGraph,
  activating,
  ready,
  closing,
  closed,
}

/// One host-owned restore identity after the old graph has actually retired.
/// Stores, acquire nonce, receipt and candidate remain attached to this attempt
/// across explicit retries. A ready graph transfers to the host only after the
/// separate service connection has confirmed its own close.
final class AppRestoreAttempt {
  AppRestoreAttempt({
    required this.process,
    required BackupArchive archive,
    this.environment = const AppGraphEnvironment(),
  }) : _archive = const BackupArchiveCodec().decode(
         const BackupArchiveCodec().encode(archive),
       );

  /// A graph transition with no imported archive. It retains the same exact
  /// maintenance and candidate owners as restoration, but only rebuilds the
  /// current durable library after a device operation has committed.
  AppRestoreAttempt.maintenance({
    required this.process,
    this.environment = const AppGraphEnvironment(),
  }) : _archive = null;

  final AppProcessServices process;
  final AppGraphEnvironment environment;
  final BackupArchive? _archive;
  static final String _bootId = 'restore-host:${_randomIdentity()}';
  final String _connectionId = 'restore-host:${_randomIdentity()}';
  final String _nonce = _randomIdentity();
  AppPreferences? _preferences;
  MusicDatabase? _database;
  AppOwnerMaintenance? _owner;
  BackupRestoreMaintenanceLease? _lease;
  BackupRestoreService? _service;
  BackupRestorePreview? _preview;
  BackupRestoreReceipt? _receipt;
  PreparedAppGraph? _candidate;
  AppDependencies? _activatedGraph;
  Future<BackupRestorePreview>? _preparing;
  Future<AppDependencies>? _finishing;
  Future<void>? _operation;
  Future<void>? _closing;
  Object? _failure;
  AppRestoreAttemptPhase _phase = AppRestoreAttemptPhase.preparing;
  bool _acquireAttempted = false;
  bool _recovered = false;
  bool _confirmStarted = false;
  bool _cancelling = false;
  bool _graphPreparationAttempted = false;
  bool _maintenanceReleased = false;
  bool _serviceClosed = false;
  bool _closeRequested = false;
  bool _closed = false;

  AppRestoreAttemptPhase get phase => _phase;
  BackupRestorePreview? get preview => _preview;
  BackupRestoreReceipt? get receipt => _receipt;
  PreparedAppGraph? get candidate => _candidate;
  Object? get failure => _failure;
  bool get hasApplied => _receipt != null;
  bool get isCancellation => _cancelling;
  bool get canCancel => !_confirmStarted && !_cancelling && !_closeRequested;

  void _checkOpen() {
    if (_closeRequested || _closed) throw StateError('恢复事务正在关闭');
  }

  Future<BackupRestorePreview> prepare() {
    try {
      _checkOpen();
      if (_archive == null) throw StateError('维护切换没有待导入的备份');
      if (_confirmStarted || _cancelling) {
        throw StateError('恢复事务已经接受确认或取消');
      }
      final selected = _preview;
      if (selected != null) return Future.value(selected);
      final existing = _preparing;
      if (existing != null) return existing;
      if (_operation != null) throw StateError('恢复事务仍在进行');
    } catch (error, stack) {
      return Future.error(error, stack);
    }
    final completion = Completer<BackupRestorePreview>();
    _preparing = completion.future;
    completion.future.ignore();
    final settled = Completer<void>();
    _operation = settled.future;
    _failure = null;
    unawaited(() async {
      try {
        final selected = await _prepare();
        completion.complete(selected);
      } catch (error, stack) {
        _failure = error;
        completion.completeError(error, stack);
      } finally {
        _preparing = null;
        _operation = null;
        settled.complete();
      }
    }());
    return completion.future;
  }

  Future<BackupRestorePreview> _prepare() async {
    _phase = AppRestoreAttemptPhase.preparing;
    await _openService();
    _checkOpen();
    if (!_recovered) {
      await _service!.recoverPending();
      _recovered = true;
    }
    _checkOpen();
    final selected = await _service!.preview(_archive!);
    _checkOpen();
    _preview = selected;
    _phase = AppRestoreAttemptPhase.awaitingConfirmation;
    return selected;
  }

  Future<void> _openService() async {
    _preferences ??= await environment.loadPreferences();
    _checkOpen();
    _database ??= await environment.openDatabase();
    _checkOpen();
    if (_lease == null) {
      _acquireAttempted = true;
      _lease = await _acquireMaintenance();
    }
    _checkOpen();
    _service ??= BackupRestoreService(
      database: _database!,
      preferences: _preferences!,
      maintenanceLease: _lease!,
    );
  }

  Future<T> withMaintenanceLease<T>(
    Future<T> Function(BackupRestoreMaintenanceLease lease) action,
  ) {
    try {
      _checkOpen();
      if (_archive != null ||
          _confirmStarted ||
          _cancelling ||
          _candidate != null ||
          _activatedGraph != null ||
          _operation != null) {
        throw StateError('当前维护阶段不能执行设备存储操作');
      }
    } catch (error, stack) {
      return Future<T>.error(error, stack);
    }
    final completion = Completer<T>();
    final settled = Completer<void>();
    _operation = settled.future;
    completion.future.ignore();
    unawaited(() async {
      try {
        await _openService();
        _checkOpen();
        if (!_recovered) {
          await _service!.recoverPending();
          _recovered = true;
        }
        _checkOpen();
        _phase = AppRestoreAttemptPhase.applying;
        final result = await action(_lease!);
        _checkOpen();
        _phase = AppRestoreAttemptPhase.awaitingConfirmation;
        completion.complete(result);
      } catch (error, stack) {
        _failure = error;
        completion.completeError(error, stack);
      } finally {
        _operation = null;
        settled.complete();
      }
    }());
    return completion.future;
  }

  Future<BackupRestoreMaintenanceLease> _acquireMaintenance() async {
    if (Platform.isAndroid) {
      final owner = _owner ??= await process.ensureOwnerMaintenance();
      return owner.acquire(nonce: _nonce);
    }
    // A lost acknowledgement retries the same tuple. A different active lease
    // remains an error; boot age, process IDs and elapsed time grant no takeover.
    return _database!.acquireBackupRestoreMaintenance(
      bootId: _bootId,
      connectionId: _connectionId,
      nonce: _nonce,
    );
  }

  Future<AppDependencies> confirm() => _finish(cancel: false);

  /// Cancellation after retirement prepares the current durable data as a new,
  /// paused graph. It never revives the already retired old graph.
  Future<AppDependencies> cancel() => _finish(cancel: true);

  Future<AppDependencies> _finish({required bool cancel}) {
    try {
      _checkOpen();
      if (!cancel && _archive == null) {
        throw StateError('维护切换只能重新接入当前曲库');
      }
      if (cancel ? _confirmStarted : _cancelling) {
        throw StateError('恢复确认与取消不能相互替换');
      }
      final existing = _finishing;
      if (existing != null) return existing;
      if (_preparing != null || _operation != null) {
        throw StateError('恢复预览仍在准备');
      }
      if (!cancel && _preview == null) {
        throw StateError('请先准备最终恢复预览');
      }
      if (cancel) {
        _cancelling = true;
      } else {
        // An unknown COMMIT outcome cannot subsequently be called cancellation.
        _confirmStarted = true;
      }
    } catch (error, stack) {
      return Future.error(error, stack);
    }
    final completion = Completer<AppDependencies>();
    _finishing = completion.future;
    completion.future.ignore();
    final settled = Completer<void>();
    _operation = settled.future;
    _failure = null;
    unawaited(() async {
      try {
        final graph = await _finishGraph(cancel: cancel);
        completion.complete(graph);
      } catch (error, stack) {
        _failure = error;
        completion.completeError(error, stack);
      } finally {
        _finishing = null;
        _operation = null;
        settled.complete();
      }
    }());
    return completion.future;
  }

  Future<AppDependencies> _finishGraph({required bool cancel}) async {
    final active = _activatedGraph;
    if (active != null) {
      await _closeServiceConnection();
      _checkOpen();
      _phase = AppRestoreAttemptPhase.ready;
      return active;
    }
    if (_candidate == null) {
      await _openService();
      _checkOpen();
      if (!_recovered) {
        await _service!.recoverPending();
        _recovered = true;
      }
      _checkOpen();
      if (!cancel && _receipt == null) await _applyConfirmedArchive();
      _checkOpen();
      _phase = AppRestoreAttemptPhase.preparingGraph;
      if (_graphPreparationAttempted) {
        await process.retryFailedGraphCleanup();
        _checkOpen();
      }
      _graphPreparationAttempted = true;
      _candidate = await AppDependencies.prepareLive(
        process: process,
        environment: environment,
        maintenanceLease: _lease!,
      );
    }
    _checkOpen();
    _phase = AppRestoreAttemptPhase.activating;
    _activatedGraph = await _candidate!.activate();
    // Successful candidate activation proves exact durable/native release. Do
    // not query its closed service connection during a later final shutdown.
    _maintenanceReleased = true;
    _checkOpen();
    await _closeServiceConnection();
    _checkOpen();
    _phase = AppRestoreAttemptPhase.ready;
    return _activatedGraph!;
  }

  Future<void> _applyConfirmedArchive() async {
    _phase = AppRestoreAttemptPhase.applying;
    final digest = sha256
        .convert(const BackupArchiveCodec().encode(_archive!))
        .toString();
    final committed = await _database!.getBackupRestoreReceipt(digest);
    _checkOpen();
    if (committed != null) {
      if (committed.preferencesPending) {
        await _service!.recoverPending();
        _checkOpen();
        final confirmed = await _database!.getBackupRestoreReceipt(digest);
        if (confirmed == null || confirmed.preferencesPending) {
          throw const BackupRestoreException('恢复设置的完成状态仍待确认，请重试');
        }
        _receipt = confirmed;
      } else {
        _receipt = committed;
      }
      return;
    }
    // apply consumes previews even when a COMMIT fails. Reissue only after
    // proving the original confirmed destination is unchanged and no receipt
    // exists. A changed destination requires a new explicit final confirmation.
    final original = _preview!;
    final current = await _service!.preview(_archive);
    _checkOpen();
    if (!current.hasSameDestinationAs(original)) {
      _preview = current;
      _confirmStarted = false;
      _phase = AppRestoreAttemptPhase.awaitingConfirmation;
      throw const BackupRestoreException('恢复目标已变化，请重新确认最终预览', stale: true);
    }
    _receipt = await _service!.apply(current);
  }

  Future<void> _closeServiceConnection() async {
    if (_serviceClosed) return;
    await _database?.close();
    _serviceClosed = true;
  }

  /// Final host shutdown owns every unexposed graph and exact maintenance
  /// exchange. A failure retains the same resources for an explicit retry.
  Future<void> close() {
    final existing = _closing;
    if (existing != null) return existing;
    if (_closed) return Future.value();
    _closeRequested = true;
    final completion = Completer<void>();
    _closing = completion.future;
    completion.future.ignore();
    unawaited(() async {
      try {
        await _operation;
        _phase = AppRestoreAttemptPhase.closing;
        final graph = _activatedGraph;
        if (graph != null) {
          try {
            await graph.dispose();
          } catch (_) {
            // The process owns optional media cleanup once the graph has
            // confirmed its native readers, audio and stores are released.
            if (!graph.hasReleasedGraphResources) rethrow;
          }
        } else {
          await _candidate?.close();
          await process.retryFailedGraphCleanup();
        }
        if (!_maintenanceReleased && _acquireAttempted) {
          // Resolve an uncertain acquire using its original nonce before any
          // release. Never abandon an acknowledged-but-unobserved capability.
          final lease = _lease ??= await _acquireMaintenance();
          _service ??= BackupRestoreService(
            database: _database!,
            preferences: _preferences!,
            maintenanceLease: lease,
          );
          final maintenance = await _database!.getBackupRestoreMaintenance();
          if (maintenance.pendingDigest != null) {
            await _service!.recoverPending();
          }
          if (Platform.isAndroid) {
            final owner = _owner ??= await process.ensureOwnerMaintenance();
            await owner.retire(lease);
          } else {
            final status = await _database!.releaseBackupRestoreMaintenance(
              lease,
            );
            if (status.blocked) {
              throw const BackupRestoreException('恢复维护释放仍待确认，请重试关闭');
            }
          }
          _maintenanceReleased = true;
        }
        await _closeServiceConnection();
        _closed = true;
        _phase = AppRestoreAttemptPhase.closed;
        completion.complete();
      } catch (error, stack) {
        _failure = error;
        _closing = null;
        completion.completeError(error, stack);
      }
    }());
    return completion.future;
  }

  static String _randomIdentity() {
    final random = Random.secure();
    return List.generate(
      16,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
  }
}
