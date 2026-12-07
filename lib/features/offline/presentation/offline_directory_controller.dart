import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../../../core/storage/app_preferences.dart';
import '../../library/domain/music_track.dart';
import '../data/offline_directory_coordinator.dart';

/// Plans a restart transaction; live download/player references never change.
class OfflineDirectoryController extends ChangeNotifier {
  OfflineDirectoryController({
    required this.preferences,
    required this.coordinator,
    required this.localLibraryRoots,
    this.localLibraryMutationInProgress,
  }) {
    try {
      _configuration = _DirectoryConfiguration.decode(
        preferences.offlineDirectoryJson,
      );
    } catch (_) {
      _configurationInvalid = true;
      _warning = '离线目录设置损坏，原曲库与文件已保留。请恢复设置后重新启动。';
    }
  }

  final AppPreferences preferences;
  final OfflineDirectoryCoordinator coordinator;
  final List<String> Function() localLibraryRoots;
  final bool Function()? localLibraryMutationInProgress;
  _DirectoryConfiguration _configuration = const _DirectoryConfiguration();
  bool _configurationInvalid = false;
  bool _available = false;
  bool _busy = false;
  bool _disposed = false;
  bool _closing = false;
  bool _retiring = false;
  bool _startupRunning = false;
  Future<void>? _startup;
  Future<void>? _mutation;
  Future<void>? _closeFuture;
  Future<void>? _retirementDrain;
  ({Object error, StackTrace stack})? _retirementFailure;
  String? _warning;
  String? _sessionRetainedRoot;

  String get activePath =>
      _configuration.activePath ?? coordinator.defaultDirectory.path;
  String get defaultPath => coordinator.defaultDirectory.path;
  bool get isDefaultLocation =>
      p.equals(p.dirname(activePath), p.dirname(defaultPath)) &&
      (p.equals(activePath, defaultPath) ||
          RegExp(r'^offline_audio_[a-f0-9]{32}$')
              .hasMatch(p.basename(activePath)));
  OfflineDirectoryPlan? get pendingPlan => _configuration.pending;
  bool get available => _available;
  bool get busy => _busy;
  bool get configurationValid => !_configurationInvalid;
  String? get warning => _warning;
  List<String> get retainedSourcePaths => List.unmodifiable({
    ..._configuration.retainedRoots,
    ?_sessionRetainedRoot,
  });
  List<String> get managedRoots => List.unmodifiable({
    defaultPath,
    activePath,
    if (pendingPlan != null) pendingPlan!.sourcePath,
    if (pendingPlan != null) pendingPlan!.targetPath,
    ...retainedSourcePaths,
  });

  Future<T> openAtStartup<T>({
    required Future<void> Function(List<MusicTrack>) reconcileCatalog,
    required Future<T> Function(Directory, OfflineDirectoryLease) openManager,
    bool hasExistingOfflineTracks = false,
  }) {
    if (_retiring || _closing || _disposed) {
      return Future.error(StateError('离线目录正在关闭，不能重新接入'));
    }
    if (_startupRunning) {
      return Future.error(StateError('离线目录正在接入'));
    }
    _startupRunning = true;
    final settled = Completer<void>();
    final completion = Completer<T>();
    // Install before a factory or coordinator callback can retire this owner.
    _startup = settled.future;
    unawaited(
      Future<T>.sync(
        () => _openAtStartup<T>(
          reconcileCatalog: reconcileCatalog,
          openManager: openManager,
          hasExistingOfflineTracks: hasExistingOfflineTracks,
        ),
      ).then(
        (value) {
          _startupRunning = false;
          settled.complete();
          completion.complete(value);
        },
        onError: (Object error, StackTrace stack) {
          _rememberRetirementFailure(error, stack);
          _startupRunning = false;
          settled.complete();
          completion.completeError(error, stack);
        },
      ),
    );
    return completion.future;
  }

  Future<T> _openAtStartup<T>({
    required Future<void> Function(List<MusicTrack>) reconcileCatalog,
    required Future<T> Function(Directory, OfflineDirectoryLease) openManager,
    required bool hasExistingOfflineTracks,
  }) async {
    if (_configurationInvalid) {
      throw const OfflineDirectoryException('离线目录设置损坏');
    }
    try {
      final result = await coordinator.openForStartup<T>(
        activePath: _configuration.activePath,
        activeStoreId: _configuration.activeStoreId,
        hasExistingOfflineTracks: hasExistingOfflineTracks,
        pendingPlan: pendingPlan,
        saveActivePath: (path) async => _save(
          _DirectoryConfiguration(
            activePath: path,
            activeStoreId: await coordinator.storeIdForDirectory(
              Directory(path),
            ),
            pending: pendingPlan,
            retainedRoots: retainedSourcePaths,
          ),
        ),
        clearPendingPlan: () {
          final previous = pendingPlan?.sourcePath;
          return _save(
            _DirectoryConfiguration(
              activePath: _configuration.activePath,
              activeStoreId: _configuration.activeStoreId,
              retainedRoots: {
                ...retainedSourcePaths,
                if (previous != null && !p.equals(previous, activePath))
                  previous,
              }.toList(),
            ),
          );
        },
        reconcileCatalog: reconcileCatalog,
        openManager: openManager,
      );
      _available = true;
      _warning = result.warning;
      _sessionRetainedRoot = result.retainedSourcePath;
      if (_sessionRetainedRoot != null &&
          !_configuration.retainedRoots.contains(_sessionRetainedRoot)) {
        try {
          await _save(
            _DirectoryConfiguration(
              activePath: _configuration.activePath,
              activeStoreId: _configuration.activeStoreId,
              pending: pendingPlan,
              retainedRoots: retainedSourcePaths,
            ),
          );
        } catch (_) {
          _warning = '新目录已接入，旧副本保留记录未能保存。请保留原目录并在下次启动时确认。';
        }
      }
      _notify();
      return result.manager;
    } catch (_) {
      _available = false;
      _warning = '离线目录暂不可用，原曲库与关联已保留。请连接原存储位置后重新启动。';
      _notify();
      rethrow;
    }
  }

  /// The picker chooses a parent; only the named app-owned child is managed.
  Future<void> selectParentDirectory(String parentPath) => _change(() async {
    if (pendingPlan != null) {
      throw const OfflineDirectoryException('请先取消当前待迁移计划，再选择其他目录');
    }
    if (!p.isAbsolute(parentPath)) {
      throw const OfflineDirectoryException('请选择本机可写的文件夹');
    }
    final target = Directory(
      p.join(parentPath, OfflineDirectoryCoordinator.managedDirectoryName),
    );
    await _plan(target);
  });

  Future<void> restoreDefaultDirectory() => _change(() async {
    if (pendingPlan != null) {
      throw const OfflineDirectoryException('请先取消当前待迁移计划');
    }
    var target = coordinator.defaultDirectory;
    // The former default may be a retained snapshot. Returning to application
    // storage uses a fresh sibling rather than overwriting that recovery copy.
    if (await target.exists()) {
      final random = Random.secure();
      final suffix = List.generate(
        16,
        (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
      ).join();
      target = Directory(
        p.join(p.dirname(defaultPath), 'offline_audio_$suffix'),
      );
    }
    await _plan(target);
  });

  Future<void> _plan(Directory target) async {
    final plan = await coordinator.plan(
      sourceDirectory: Directory(activePath),
      targetDirectory: target,
      localLibraryRoots: localLibraryRoots(),
    );
    await _save(
      _DirectoryConfiguration(
        activePath: _configuration.activePath,
        activeStoreId: _configuration.activeStoreId,
        pending: plan,
        retainedRoots: retainedSourcePaths,
      ),
    );
    _warning = null;
  }

  Future<void> cancelPending() => _change(() async {
    final plan = pendingPlan;
    if (plan == null) return;
    await coordinator.cancelPending(plan);
    await _save(
      _DirectoryConfiguration(
        activePath: _configuration.activePath,
        activeStoreId: _configuration.activeStoreId,
        retainedRoots: {...retainedSourcePaths, plan.targetPath}.toList(),
      ),
    );
    _warning = null;
  });

  Future<void> _change(Future<void> Function() action) {
    if (_retiring) return Future.error(StateError('离线目录正在关闭，不能修改计划'));
    if (_busy || _startupRunning || _disposed || _closing) {
      return Future.value();
    }
    if (localLibraryMutationInProgress?.call() ?? false) {
      return Future.error(const OfflineDirectoryException('音乐文件夹正在重新定位，请稍后重试'));
    }
    // Claim and register before the first notification: a listener may start
    // another directory action or close the application synchronously.
    _busy = true;
    final completion = Completer<void>();
    _mutation = completion.future;
    unawaited(
      _applyChange(action).then(
        completion.complete,
        onError: (Object error, StackTrace stack) {
          _rememberRetirementFailure(error, stack);
          completion.completeError(error, stack);
        },
      ),
    );
    return completion.future;
  }

  Future<void> _applyChange(Future<void> Function() action) async {
    _notify();
    try {
      if (_configurationInvalid) {
        throw const OfflineDirectoryException('请先恢复损坏的离线目录设置');
      }
      await action();
    } finally {
      _busy = false;
      _notify();
    }
  }

  Future<void> _save(_DirectoryConfiguration next) async {
    try {
      await preferences.setOfflineDirectoryJson(next.encode());
      _configuration = next;
    } catch (error, stack) {
      _rememberRetirementFailure(error, stack);
      // The platform may accept a write before its acknowledgement fails.
      // Reconcile the visible state with the durable readback in either case.
      try {
        _configuration = _DirectoryConfiguration.decode(
          preferences.offlineDirectoryJson,
        );
      } catch (_) {}
      rethrow;
    }
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  void _rememberRetirementFailure(Object error, StackTrace stack) {
    _retirementFailure ??= (error: error, stack: stack);
  }

  /// Closes plan and startup admission without releasing the coordinator lock.
  /// Previously accepted operations retain their raw preference writer.
  void beginRetirement() {
    _retiring = true;
  }

  /// Confirms physical operation completion and reloads the durable directory
  /// record under the existing preference queue. A failed accepted operation is
  /// still reported; an explicit retry only rereads, never replays its mutation.
  Future<void> drainForRetirement() {
    final existing = _retirementDrain;
    if (existing != null) return existing;
    beginRetirement();
    final completion = Completer<void>();
    _retirementDrain = completion.future;
    unawaited(() async {
      try {
        await _startup;
        await _mutation?.catchError((Object _) {});
        final _DirectoryConfiguration confirmed;
        try {
          confirmed = await preferences.withExportSnapshot((_) async {
            return _DirectoryConfiguration.decode(
              preferences.offlineDirectoryJson,
            );
          });
        } catch (_) {
          _configurationInvalid = true;
          _warning = '离线目录设置尚未确认，原有文件与关联已保留，请重试确认后再恢复数据。';
          rethrow;
        }
        _configuration = confirmed;
        _configurationInvalid = false;
        // The action's caller keeps its original failure. Report it once more
        // to the restore owner after durable state has actually been observed.
        // A later explicit drain may reconfirm that state without new writes.
        final failure = _retirementFailure;
        _retirementFailure = null;
        if (failure != null) {
          Error.throwWithStackTrace(failure.error, failure.stack);
        }
        completion.complete();
      } catch (error, stack) {
        if (identical(_retirementDrain, completion.future)) {
          _retirementDrain = null;
        }
        completion.completeError(error, stack);
      }
    }());
    return completion.future;
  }

  Future<void> close() => _closeFuture ??= _close();

  Future<void> _close() async {
    _closing = true;
    beginRetirement();
    try {
      await _startup;
      await _mutation?.catchError((Object _) {});
      await coordinator.close();
    } finally {
      dispose();
    }
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    super.dispose();
  }
}

final class _DirectoryConfiguration {
  const _DirectoryConfiguration({
    this.activePath,
    this.activeStoreId,
    this.pending,
    this.retainedRoots = const [],
  });

  final String? activePath;
  final String? activeStoreId;
  final OfflineDirectoryPlan? pending;
  final List<String> retainedRoots;

  static _DirectoryConfiguration decode(String? raw) {
    if (raw == null) return const _DirectoryConfiguration();
    final data = jsonDecode(raw);
    if (data is! Map || data['version'] != 1) {
      throw const FormatException('Invalid offline directory settings');
    }
    String? path(Object? value) {
      if (value == null) return null;
      if (value is! String ||
          value.contains('\u0000') ||
          !p.isAbsolute(value)) {
        throw const FormatException('Invalid offline directory path');
      }
      return value;
    }

    final roots = data['retainedRoots'];
    final storeId = data['activeStoreId'];
    if (storeId != null &&
        (storeId is! String || !RegExp(r'^[a-f0-9]{32}$').hasMatch(storeId))) {
      throw const FormatException('Invalid offline store identity');
    }
    if (roots is! List) {
      throw const FormatException('Invalid retained directories');
    }
    return _DirectoryConfiguration(
      activePath: path(data['activePath']),
      activeStoreId: storeId as String?,
      pending: data['pending'] == null
          ? null
          : OfflineDirectoryPlan.fromJson(data['pending']),
      retainedRoots: [
        for (final root in roots)
          path(root) ?? (throw const FormatException('Null retained root')),
      ],
    );
  }

  String encode() => jsonEncode({
    'version': 1,
    'activePath': activePath,
    'activeStoreId': activeStoreId,
    'pending': pending?.toJson(),
    'retainedRoots': retainedRoots,
  });
}
