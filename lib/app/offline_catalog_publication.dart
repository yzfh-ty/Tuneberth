import 'dart:async';

import '../core/lifecycle/runtime_graph_lifecycle.dart';
import '../core/storage/music_database.dart';
import '../features/library/data/tuneberth_library_repository.dart';
import '../features/library/domain/music_track.dart';
import '../features/library/presentation/library_controller.dart';

/// Composition-owned catalog authority retained through download suspension.
/// Each complete snapshot owns only its own DB/acknowledgement work; retaining
/// this object does not hold a Library continuation or its retirement drain.
final class OfflineCatalogPublication {
  OfflineCatalogPublication({
    required this._publishCatalog,
    required this._catalogRevision,
    required this._refreshCatalog,
    required this._isGraphActive,
  });

  factory OfflineCatalogPublication.forGraph({
    required TuneberthLibraryRepository repository,
    required MusicDatabase database,
    required LibraryController library,
    required RuntimeGraphLifecycle lifecycle,
  }) => OfflineCatalogPublication(
    publishCatalog: repository.syncOfflineTracks,
    catalogRevision: database.getCatalogRevision,
    refreshCatalog: (revision) =>
        library.reloadCatalog(minimumRevision: revision),
    isGraphActive: () => lifecycle.isActive,
  );

  final Future<void> Function(List<MusicTrack>) _publishCatalog;
  final Future<int> Function() _catalogRevision;
  final Future<void> Function(int) _refreshCatalog;
  final bool Function() _isGraphActive;
  final _accepted = <Future<void>>{};
  Future<void> _tail = Future.value();
  Future<void>? _sealing;
  ({Object error, StackTrace stack})? _lastFailure;
  bool _sealed = false;

  Future<void> publish(List<MusicTrack> tracks) {
    if (_sealed) return Future.error(StateError('离线曲库发布已关闭'));
    final snapshot = List<MusicTrack>.unmodifiable(tracks);
    if (snapshot.any((track) => !track.isOffline)) {
      return Future.error(ArgumentError('离线曲库只能发布已下载的本机副本'));
    }
    // Register before invoking even an injected writer: its callback may
    // synchronously seal this lane. Caller list changes cannot alter the task.
    final completion = Completer<void>();
    _accepted.add(completion.future);
    final operation = _tail.then((_) async {
      try {
        await _publishCatalog(snapshot);
        final revision = await _catalogRevision();
        if (revision < 0) throw StateError('离线曲库提交修订未能确认');
        if (_isGraphActive()) await _refreshCatalog(revision);
        // A later explicitly submitted complete snapshot confirms authority
        // after a historical failure. No failed transaction is auto-replayed.
        _lastFailure = null;
      } catch (error, stack) {
        _lastFailure = (error: error, stack: stack);
        rethrow;
      }
    });
    _tail = operation.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    unawaited(
      _tail.then((_) {
        _accepted.remove(completion.future);
        completion.complete();
      }),
    );
    return operation;
  }

  /// Call only after every producer is physically unable to publish again.
  /// Sealing revokes new callbacks synchronously and waits accepted DB writes,
  /// revision reads and any already accepted live projection acknowledgements.
  /// An unconfirmed final snapshot remains a failure on every later seal call.
  Future<void> sealAndDrain() {
    final existing = _sealing;
    if (existing != null) return existing;
    _sealed = true;
    final completion = Completer<void>();
    _sealing = completion.future;
    unawaited(() async {
      try {
        await _tail;
        await Future.wait(_accepted.toList());
        final failure = _lastFailure;
        if (failure != null) {
          Error.throwWithStackTrace(failure.error, failure.stack);
        }
        completion.complete();
      } catch (error, stack) {
        completion.completeError(error, stack);
      }
    }());
    return completion.future;
  }
}
