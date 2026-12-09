import 'dart:async';

import 'package:flutter/foundation.dart';

import 'app_runtime_host.dart';

enum AppStartupPhase {
  idle,
  starting,
  ready,
  failed,
  closing,
  closeFailed,
  closed,
}

/// Owns the exact process/runtime attempt until its shutdown is confirmed.
/// A factory returns synchronously before any graph acquisition begins. A
/// failed factory remains responsible for acquisitions it never returned.
final class AppStartupController extends ChangeNotifier {
  AppStartupController({required this.createRuntime});

  final AppRuntimeHost Function() createRuntime;
  AppRuntimeHost? _runtime;
  Future<void>? _starting;
  Future<void>? _closing;
  AppStartupPhase _phase = AppStartupPhase.idle;
  Object? _startupFailure;
  Object? _cleanupFailure;
  Object? _closeFailure;
  bool _closedToStartup = false;
  bool _disposed = false;
  int _generation = 0;

  AppStartupPhase get phase => _phase;
  Object? get startupFailure => _startupFailure;
  Object? get cleanupFailure => _cleanupFailure;
  Object? get closeFailure => _closeFailure;
  int get generation => _generation;
  bool get canRetry =>
      !_closedToStartup &&
      _phase == AppStartupPhase.failed &&
      _starting == null;
  AppRuntimeHost? get runtime =>
      !_closedToStartup && _phase == AppStartupPhase.ready ? _runtime : null;

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  Future<void> start() {
    if (_closedToStartup) {
      return Future.error(StateError('播放器启动已被退出撤回'));
    }
    final existing = _starting;
    if (existing != null) return existing;
    if (_phase == AppStartupPhase.ready) return Future.value();
    return _launch();
  }

  Future<void> retry() {
    final existing = _starting;
    if (existing != null && !_closedToStartup) return existing;
    if (!canRetry) return Future.error(StateError('没有待重试的播放器启动'));
    return _launch();
  }

  Future<void> _launch() {
    final completion = Completer<void>();
    _starting = completion.future;
    completion.future.ignore();
    _phase = AppStartupPhase.starting;
    _startupFailure = null;
    _cleanupFailure = null;
    _closeFailure = null;
    _notify();
    unawaited(() async {
      try {
        final previous = _runtime;
        if (previous != null) {
          try {
            await previous.close();
          } catch (error) {
            _cleanupFailure = error;
            rethrow;
          }
          if (identical(_runtime, previous)) _runtime = null;
        }
        _checkStarting();
        final runtime = createRuntime();
        // Register a returned owner even if the synchronous factory reentered
        // final close. Shutdown waits this attempt before closing that owner.
        _runtime = runtime;
        _generation++;
        _checkStarting();
        await runtime.start();
        _checkStarting();
        if (!runtime.isReady) throw StateError('播放器启动尚未确认完成');
        _phase = AppStartupPhase.ready;
        completion.complete();
      } catch (error, stack) {
        _startupFailure = error;
        if (!_closedToStartup) _phase = AppStartupPhase.failed;
        completion.completeError(error, stack);
      } finally {
        _starting = null;
        _notify();
      }
    }());
    return completion.future;
  }

  void _checkStarting() {
    if (_closedToStartup) throw StateError('播放器启动已被退出撤回');
  }

  Future<void> close() {
    final existing = _closing;
    if (existing != null) return existing;
    if (_phase == AppStartupPhase.closed) return Future.value();
    _closedToStartup = true;
    _phase = AppStartupPhase.closing;
    _closeFailure = null;
    final completion = Completer<void>();
    _closing = completion.future;
    completion.future.ignore();
    // Fence a known runtime before waiting for its accepted start operation.
    final acceptedClose = _runtime?.close();
    acceptedClose?.ignore();
    _notify();
    unawaited(() async {
      try {
        await _starting?.then<void>((_) {}, onError: (Object _) {});
        if (acceptedClose != null) await acceptedClose;
        // The factory can return a runtime after synchronously reentering
        // close. The final read includes that late returned owner as well.
        await _runtime?.close();
        _runtime = null;
        _phase = AppStartupPhase.closed;
        completion.complete();
      } catch (error, stack) {
        _closeFailure = error;
        _phase = AppStartupPhase.closeFailed;
        _closing = null;
        completion.completeError(error, stack);
      } finally {
        _notify();
      }
    }());
    return completion.future;
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
