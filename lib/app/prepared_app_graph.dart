import 'dart:async';

import '../core/lifecycle/runtime_graph_lifecycle.dart';
import '../core/storage/music_database_restore.dart';
import '../features/playback/domain/playback_session_snapshot.dart';
import 'app_dependencies.dart';

/// An unexposed, read-only candidate. Ordinary graph services cannot be reached
/// until a future host activation protocol has confirmed maintenance release.
/// Closing a failed/abandoned candidate never persists its hydrated session.
final class PreparedAppGraph {
  PreparedAppGraph.internal({
    required this._dependencies,
    required this._lifecycle,
    required this.snapshot,
    required this.session,
    required this._onClosed,
  });

  final AppDependencies _dependencies;
  final RuntimeGraphLifecycle _lifecycle;
  final void Function() _onClosed;
  final MusicDatabasePreparationSnapshot snapshot;
  final PlaybackSessionSnapshot? session;
  Future<void>? _closing;
  bool _closed = false;

  RuntimeGraphPhase get phase => _lifecycle.phase;

  Future<void> close() {
    final existing = _closing;
    if (existing != null) return existing;
    if (_closed) return Future.value();
    final completion = Completer<void>();
    _closing = completion.future;
    unawaited(() async {
      try {
        await _dependencies.dispose();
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
