import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../../core/owner/owner_storage.dart';
import '../domain/android_offline_storage.dart';
import '../domain/offline_downloads.dart';
import '../domain/offline_media_store.dart';

typedef AndroidOfflineStorePicker = Future<OfflineNativeStore?> Function(
  OfflineNativeStore? currentStore,
);
typedef AndroidOfflineStorageApply = Future<void> Function(
  AndroidOfflineStorageSnapshot expected,
  String planId,
);

/// A UI projection and command producer, never a store or migration owner.
/// The process host owns an apply handoff, so retiring this UI graph does not
/// await the very host operation that is waiting for that graph to retire.
class AndroidOfflineDirectoryController extends ChangeNotifier {
  AndroidOfflineDirectoryController({
    required this.client,
    required this.pickStore,
    this.applyThroughHost,
  }) {
    _invalidations = client.invalidations.listen(
      (_) {
        if (_accepting) unawaited(refresh().catchError((Object _) {}));
      },
      onError: (Object _) {
        if (!_accepting) return;
        _connectionState = OfflineConnectionState.unavailable;
        _warning = '后台存储连接暂不可用，请重试；原目录与下载记录已保留。';
        notifyListeners();
      },
    );
  }
  final OwnerStorageClient client;
  final AndroidOfflineStorePicker pickStore;
  final AndroidOfflineStorageApply? applyThroughHost;
  late final StreamSubscription<void> _invalidations;
  AndroidOfflineStorageSnapshot? _snapshot;
  OfflineConnectionState _connectionState = OfflineConnectionState.initializing;
  String? _warning;
  Future<void>? _refreshing;
  Future<void>? _mutation;
  Future<void>? _handoff;
  Future<void>? _closing;
  bool _accepting = true;
  bool _disposed = false;
  int _generation = 0;

  AndroidOfflineStorageSnapshot? get snapshot => _snapshot;
  OfflineConnectionState get connectionState => _connectionState;
  bool get busy => _mutation != null || _handoff != null;
  bool get refreshing => _refreshing != null;
  bool get canApply =>
      _accepting &&
      _snapshot?.pending != null &&
      _snapshot?.configurationValid == true &&
      !busy;
  String? get warning => _warning ?? _snapshot?.warning;

  void _notify() {
    if (!_disposed && _accepting) notifyListeners();
  }

  Future<void> refresh({bool checkHealth = false}) {
    if (!_accepting) return Future.error(StateError('存储界面已关闭'));
    final existing = _refreshing;
    if (existing != null) return existing;
    final generation = _generation;
    final completion = Completer<void>();
    _refreshing = completion.future;
    unawaited(() async {
      try {
        final state = await client.snapshot(refresh: checkHealth);
        if (_accepting && generation == _generation) {
          _snapshot = state;
          _connectionState = OfflineConnectionState.ready;
          _warning = null;
        }
        completion.complete();
      } catch (error, stack) {
        if (_accepting && generation == _generation) {
          _connectionState = OfflineConnectionState.unavailable;
          _warning = '后台存储连接暂不可用，请重试；原目录与下载记录已保留。';
        }
        completion.completeError(error, stack);
      } finally {
        _refreshing = null;
        _notify();
      }
    }());
    _notify();
    return completion.future;
  }

  Future<void> _mutate(Future<AndroidOfflineStorageSnapshot?> Function() work) {
    if (!_accepting || busy) return Future.error(StateError('存储操作正在进行或界面已关闭'));
    final completion = Completer<void>();
    _mutation = completion.future;
    unawaited(() async {
      try {
        final state = await work();
        if (_accepting && state != null) {
          _snapshot = state;
          _warning = null;
          _connectionState = OfflineConnectionState.ready;
        }
        completion.complete();
      } catch (error, stack) {
        if (_accepting) {
          _warning = error is AndroidOfflineStorageException
              ? error.message
              : '目录操作未能确认，请刷新检查后重试；原有音频与关联已保留。';
        }
        completion.completeError(error, stack);
      } finally {
        _mutation = null;
        _notify();
      }
    }());
    _notify();
    return completion.future;
  }

  AndroidOfflineStorageSnapshot _expected() {
    final state = _snapshot;
    if (!_accepting ||
        state == null ||
        !state.configurationValid ||
        _connectionState != OfflineConnectionState.ready) {
      throw const AndroidOfflineStorageException('请先刷新离线目录状态。');
    }
    return state;
  }

  Future<void> chooseStore() => _mutate(() async {
    final expected = _expected();
    final store = await pickStore(expected.active?.nativeStore);
    if (!_accepting || store == null) return null;
    return client.plan(expected: expected, targetStore: store);
  });

  Future<void> restorePrivateStore() => _mutate(
    () async => client.plan(expected: _expected(), targetStore: null),
  );

  Future<void> cancelPlan() => _mutate(() async {
    final expected = _expected();
    final plan = expected.pending;
    if (plan == null) return null;
    return client.cancel(expected: expected, planId: plan.id);
  });

  Future<void> applyPlan({AndroidOfflineStorageApply? throughHost}) {
    final callback = throughHost ?? applyThroughHost;
    final expected = _expected();
    final plan = expected.pending;
    if (callback == null || plan == null || busy) {
      return Future.error(const AndroidOfflineStorageException('迁移尚未准备好。'));
    }
    final completion = Completer<void>();
    _handoff = completion.future;
    // Reserve the host handoff synchronously. It may retire this exact graph
    // before returning its Future; that accepted process operation owns itself.
    final Future<void> operation;
    try {
      operation = callback(expected, plan.id);
    } catch (error, stack) {
      _handoff = null;
      return Future.error(error, stack);
    }
    unawaited(
      operation
          .then<void>(
            (_) {
              completion.complete();
            },
            onError: (Object error, StackTrace stack) {
              if (_accepting) _warning = '迁移未完成，请在恢复界面重试；音频与恢复记录已保留。';
              completion.completeError(error, stack);
            },
          )
          .whenComplete(() {
            _handoff = null;
            _notify();
          }),
    );
    _notify();
    return completion.future;
  }

  void beginRetirement() {
    _accepting = false;
    _generation++;
  }

  Future<void> close() {
    final existing = _closing;
    if (existing != null) return existing;
    beginRetirement();
    return _closing = () async {
      await _invalidations.cancel();
      await _refreshing?.catchError((Object _) {});
      await _mutation?.catchError((Object _) {});
      // _handoff belongs to AppRuntimeHost, not to this retiring UI graph.
      _disposed = true;
      _connectionState = OfflineConnectionState.closed;
      super.dispose();
    }();
  }
}
