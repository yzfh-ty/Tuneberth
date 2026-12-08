import 'dart:async';

import 'package:flutter/foundation.dart';

import '../features/library/domain/music_track.dart';
import '../features/library/domain/track_metadata_override.dart';
import '../features/offline/domain/offline_download.dart';
import '../features/offline/domain/offline_downloads.dart';
import '../features/playback/domain/playback_source.dart';

/// Graph-facing download admission without ownership of the download runtime.
///
/// Retirement drains accepted command acknowledgements. A successful enqueue
/// only acknowledges admission; composition must separately drain execution and
/// catalog publication before releasing their actual owners.
final class AppDownloadCommands implements OfflineDownloads {
  AppDownloadCommands({required this._downloads, this._sourceTrack});

  final OfflineDownloads _downloads;
  final MusicTrack? Function(MusicTrack)? _sourceTrack;

  MusicTrack _sourceMetadata(MusicTrack selected) {
    final original = TrackMetadataOverride.originalSourceOf(selected);
    final current = _sourceTrack?.call(selected);
    final raw = current == null
        ? null
        : TrackMetadataOverride.originalSourceOf(current);
    if (raw == null ||
        raw.id != original.id ||
        raw.sourceType != original.sourceType ||
        raw.sourceId != original.sourceId ||
        raw.filePath != original.filePath ||
        raw.sha1.toLowerCase() != original.sha1.toLowerCase() ||
        raw.fileSize != original.fileSize ||
        raw.modifiedAt != original.modifiedAt ||
        raw.fileModifiedMicros != original.fileModifiedMicros ||
        raw.pickCode != original.pickCode ||
        raw.parentId != original.parentId ||
        raw.fileName != original.fileName ||
        raw.extension != original.extension ||
        raw.restoredFrom != original.restoredFrom ||
        raw.isTemporary != original.isTemporary) {
      // Preserve the selected old source, including its content/version, when
      // it was removed or replaced. Only the display labels are stripped.
      return original;
    }
    return raw;
  }

  final _accepted = <Future<void>>{};
  Future<void>? _draining;
  bool _accepting = true;

  @override
  OfflineConnectionState get connectionState => _downloads.connectionState;
  @override
  String? get errorMessage => _downloads.errorMessage;
  @override
  List<OfflineDownload> get entries => List.unmodifiable(_downloads.entries);
  @override
  OfflineDownload? entryFor(MusicTrack track) => _downloads.entryFor(track);
  @override
  int? get storageQuotaBytes => _downloads.storageQuotaBytes;
  @override
  int get storageCommittedBytes => _downloads.storageCommittedBytes;

  @override
  void addListener(VoidCallback listener) => _downloads.addListener(listener);
  @override
  void removeListener(VoidCallback listener) =>
      _downloads.removeListener(listener);

  Future<T> _run<T>(Future<T> Function() action) {
    if (!_accepting) return Future<T>.error(StateError('下载运行图正在关闭'));

    // Register before invoking external code, including iterable enumeration:
    // a synchronous notification can start retirement before it returns a
    // future. The marker represents settlement, not a replayable operation.
    final completion = Completer<void>();
    _accepted.add(completion.future);
    void release() {
      _accepted.remove(completion.future);
      completion.complete();
    }

    try {
      final operation = action();
      unawaited(
        operation.then<void>(
          (_) => release(),
          onError: (Object _, StackTrace _) => release(),
        ),
      );
      return operation;
    } catch (error, stack) {
      release();
      return Future<T>.error(error, stack);
    }
  }

  @override
  Future<void> enqueue(MusicTrack track) =>
      _run(() => _downloads.enqueue(_sourceMetadata(track)));

  @override
  Future<OfflineEnqueueBatchResult> enqueueBatch(Iterable<MusicTrack> tracks) =>
      _run(
        () => _downloads.enqueueBatch(
          List.unmodifiable(tracks.map(_sourceMetadata)),
        ),
      );

  @override
  Future<void> pause(String id) => _run(() => _downloads.pause(id));
  @override
  Future<void> resume(String id) => _run(() => _downloads.resume(id));
  @override
  Future<void> cancel(String id) => _run(() => _downloads.cancel(id));
  @override
  Future<void> retry(String id) => _run(() => _downloads.retry(id));
  @override
  Future<void> remove(String id) => _run(() => _downloads.remove(id));

  // Resolving a verified source can repair its manifest and catalog, so this
  // apparent read must hold the same admission/drain boundary as mutations.
  @override
  Future<PlaybackSource?> resolveLocalSource(MusicTrack track) =>
      _run(() => _downloads.resolveLocalSource(track));

  @override
  Future<void> setStorageQuotaBytes(int? value) =>
      _run(() => _downloads.setStorageQuotaBytes(value));

  /// Pure admission closure; never cancels intent or closes a shared Owner.
  void beginRetirement() => _accepting = false;

  /// Waits for actual command futures, including their durable acknowledgements.
  /// Errors remain with their callers; draining never retries a failed command.
  Future<void> drainAccepted() {
    beginRetirement();
    final existing = _draining;
    if (existing != null) return existing;
    final completion = Completer<void>();
    _draining = completion.future;
    unawaited(() async {
      while (_accepted.isNotEmpty) {
        await Future.wait(_accepted.toList());
      }
      completion.complete();
    }());
    return completion.future;
  }
}
