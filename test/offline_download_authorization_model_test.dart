import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/offline/domain/offline_download.dart';

const _track = MusicTrack(
  id: '115:stable-file',
  sourceId: 'stable-file',
  sourceType: MusicSourceType.cloud115,
  title: '稳定文件身份',
  extension: 'flac',
  fileSize: 4096,
  sha1: '0123456789012345678901234567890123456789',
);

OfflineDownload _entry({int? generation}) => OfflineDownload(
  id: 'stable-cache-id',
  accountId: 'same-account',
  authorizationGeneration: generation,
  track: _track,
  status: OfflineDownloadStatus.queued,
  filePath: '/unopened/stable.flac',
  receivedBytes: 1024,
  totalBytes: 4096,
  systemInterrupted: true,
);

void main() {
  test('legacy entries remain unbound through status and progress updates', () {
    final legacy = _entry();
    expect(legacy.authorizationGeneration, isNull);
    for (final status in OfflineDownloadStatus.values) {
      final updated = legacy.copyWith(status: status, receivedBytes: 2048);
      expect(updated.authorizationGeneration, isNull);
      expect(updated.id, legacy.id);
      expect(updated.localTrack.id, legacy.localTrack.id);
    }
  });

  test(
    'authorization rebinding preserves account/file and offline identity',
    () {
      final original = _entry(generation: 3);
      final rebound = original.copyWith(authorizationGeneration: 9);
      expect(original.authorizationGeneration, 3);
      expect(rebound.authorizationGeneration, 9);
      expect(rebound.id, original.id);
      expect(rebound.accountId, original.accountId);
      expect(rebound.filePath, original.filePath);
      expect(identical(rebound.track, original.track), isTrue);
      expect(rebound.receivedBytes, original.receivedBytes);
      expect(rebound.contentSha1, original.contentSha1);
      expect(rebound.systemInterrupted, isTrue);
      expect(rebound.localTrack.id, original.localTrack.id);
      expect(rebound.localTrack.sha1, original.localTrack.sha1);
    },
  );

  test(
    'ordinary updates retain generation and explicit clearing is required',
    () {
      final original = _entry(generation: 7);
      final paused = original.copyWith(status: OfflineDownloadStatus.paused);
      expect(paused.authorizationGeneration, 7);
      expect(paused.systemInterrupted, isFalse);
      expect(
        paused.copyWith(authorizationGeneration: null).authorizationGeneration,
        7,
      );
      expect(
        paused
            .copyWith(clearAuthorizationGeneration: true)
            .authorizationGeneration,
        isNull,
      );
      expect(
        paused
            .copyWith(
              authorizationGeneration: 12,
              clearAuthorizationGeneration: true,
            )
            .authorizationGeneration,
        isNull,
      );
      final completed = original.copyWith(
        status: OfflineDownloadStatus.completed,
      );
      expect(completed.authorizationGeneration, 7);
      expect(completed.localTrack.sourceType, MusicSourceType.offline);
      expect(completed.localTrack.id, original.localTrack.id);
    },
  );

  test(
    'task generations accept the exact safe positive integer boundaries',
    () {
      expect(_entry(generation: 1).authorizationGeneration, 1);
      expect(
        _entry(generation: OfflineDownload.maximumAuthorizationGeneration)
            .authorizationGeneration,
        9007199254740991,
      );
      for (final invalid in [0, -1, 9007199254740992]) {
        expect(() => _entry(generation: invalid), throwsAssertionError);
      }
    },
  );
}
