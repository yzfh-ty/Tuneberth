import 'package:flutter/foundation.dart';

import '../../library/domain/music_track.dart';
import '../../playback/domain/playback_source.dart';
import 'offline_download.dart';

enum OfflineConnectionState { initializing, ready, unavailable, closed }

/// The download runtime cannot currently confirm a usable offline source.
final class OfflineDownloadsUnavailableException implements Exception {
  const OfflineDownloadsUnavailableException();

  @override
  String toString() => '离线存储暂不可用';
}

/// Observable access to downloads without ownership of their execution runtime.
///
/// Check [connectionState] before treating an empty projection as an empty
/// download library. Successful commands have updated the local projection
/// before their returned future completes.
abstract interface class OfflineDownloads implements Listenable {
  OfflineConnectionState get connectionState;
  String? get errorMessage;
  List<OfflineDownload> get entries;
  OfflineDownload? entryFor(MusicTrack track);
  int? get storageQuotaBytes;
  int get storageCommittedBytes;

  Future<void> enqueue(MusicTrack track);
  Future<OfflineEnqueueBatchResult> enqueueBatch(Iterable<MusicTrack> tracks);
  Future<void> pause(String id);
  Future<void> resume(String id);
  Future<void> cancel(String id);
  Future<void> retry(String id);
  Future<void> remove(String id);
  Future<PlaybackSource?> resolveLocalSource(MusicTrack track);
  Future<void> setStorageQuotaBytes(int? value);
}
