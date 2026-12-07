import 'dart:async';

import '../core/lifecycle/runtime_graph_lifecycle.dart';
import '../core/storage/music_database_restore.dart';
import '../features/playback/domain/playback_session_snapshot.dart';
import 'app_dependencies.dart';

/// An unexposed, read-only candidate. Ordinary graph services cannot be reached
/// until exact maintenance release and deferred service activation complete.
/// Closing a failed/abandoned candidate never persists its hydrated session.
final class PreparedAppGraph {
  PreparedAppGraph.internal({
    required this._dependencies,
    required this._lifecycle,
    required this.snapshot,
    required this.session,
    required this._onClosed,
    required this._activate,
    required this._transferOwnership,
    required this._onActivated,
    required this._closeDependencies,
  });

  final AppDependencies _dependencies;
  final RuntimeGraphLifecycle _lifecycle;
  final void Function() _onClosed;
  final Future<void> Function() _activate;
  final void Function() _transferOwnership;
  final void Function() _onActivated;
  final Future<void> Function() _closeDependencies;
  final MusicDatabasePreparationSnapshot snapshot;
  final PlaybackSessionSnapshot? session;
  Future<void>? _closing;
  Future<AppDependencies>? _activating;
  AppDependencies? _activated;
  bool _closeRequested = false;
  bool _closed = false;

  RuntimeGraphPhase get phase => _lifecycle.phase;

  /// Retries the same candidate and confirmed activation stages. In particular,
  /// a failure after release never reapplies an archive or acquires a new lease.
  Future<AppDependencies> activate() {
    if (_closeRequested || _closed) {
      return Future.error(StateError('候选播放器已开始关闭'));
    }
    final active = _activated;
    if (active != null) return Future.value(active);
    final existing = _activating;
    if (existing != null) return existing;
    if (_lifecycle.phase == RuntimeGraphPhase.prepared) {
      _lifecycle.beginActivation();
    }
    if (_lifecycle.phase != RuntimeGraphPhase.activating) {
      return Future.error(StateError('候选播放器不能激活'));
    }
    final completion = Completer<AppDependencies>();
    _activating = completion.future;
    completion.future.ignore();
    unawaited(() async {
      try {
        await _activate();
        if (_closeRequested) throw StateError('候选播放器激活已被关闭');
        _transferOwnership();
        _lifecycle.activate();
        _activated = _dependencies;
        // Optional background restoration cannot undo a published generation.
        // Its own operations retain and report recoverable failures.
        try {
          _onActivated();
        } catch (_) {
          // Readiness and native ownership already transferred successfully.
        }
        completion.complete(_dependencies);
      } catch (error, stack) {
        completion.completeError(error, stack);
      } finally {
        if (identical(_activating, completion.future)) _activating = null;
      }
    }());
    return completion.future;
  }

  Future<void> close() {
    // Ownership has moved to AppDependencies. An old preview/candidate handle
    // must not be able to retire the now live player.
    if (_activated != null) return Future.value();
    final existing = _closing;
    if (existing != null) return existing;
    if (_closed) return Future.value();
    _closeRequested = true;
    final completion = Completer<void>();
    _closing = completion.future;
    unawaited(() async {
      try {
        await _activating?.catchError((Object _) => _dependencies);
        try {
          await _closeDependencies();
        } catch (_) {
          // Activation can reach the process media session before its snapshot
          // fails. Once graph resources are confirmed gone, release this
          // residence so the process can finish optional media cleanup.
          if (!_dependencies.hasReleasedGraphResources) rethrow;
        }
        _lifecycle.retire();
        _lifecycle.finishRetirement();
        _closed = true;
        _onClosed();
        completion.complete();
      } catch (error, stack) {
        _closing = null;
        completion.completeError(error, stack);
      }
    }());
    return completion.future;
  }
}
