import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/core/backup/backup_restore_identity.dart';
import 'package:tuneberth/core/storage/music_database.dart';
import 'package:tuneberth/core/storage/music_database_restore.dart';
import 'package:tuneberth/features/library/data/media_relink_service.dart';
import 'package:tuneberth/features/library/domain/media_content_verification.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';

const _library = '11111111111111111111111111111111';
const _origin = RestoredTrackOrigin(
  libraryId: _library,
  trackId: 'local:old',
  sourceType: MusicSourceType.local,
);
final _missing = MusicTrack(
  id: backupRestoredTrackId(_library, _origin.trackId),
  sourceId: '',
  sourceType: MusicSourceType.unresolved,
  title: 'Restored song',
  fileSize: 2048,
  sha1: List.filled(40, 'a').join(),
  restoredFrom: _origin,
);
final _target = MusicTrack(
  id: 'local:current',
  sourceId: '/music',
  sourceType: MusicSourceType.local,
  title: 'Current song',
  filePath: '/music/current.flac',
  fileName: 'current.flac',
  extension: 'flac',
  fileSize: _missing.fileSize,
  sha1: _missing.sha1,
  modifiedAt: 123,
  fileModifiedMicros: 123456,
);

final class _Verifier implements MediaContentVerifier {
  var verifications = 0;
  var rechecks = 0;
  var closes = 0;
  bool closed = false;

  @override
  Future<VerifiedMediaContent> verifyTarget(
    MusicTrack selectedTarget, {
    required MediaContentFingerprint expected,
    bool Function()? isCancelled,
  }) async {
    verifications++;
    if (selectedTarget.id != _target.id || expected.sha1 != _missing.sha1) {
      throw StateError('Unexpected test input');
    }
    return VerifiedMediaContent(
      trackId: selectedTarget.id,
      fingerprint: expected,
      sourceScope: {'kind': 'test', 'id': selectedTarget.id},
      recheck: (cancelled) async {
        rechecks++;
        if (closed || (cancelled?.call() ?? false)) {
          throw const MediaContentVerificationException(
            MediaContentVerificationFailure.cancelled,
          );
        }
      },
    );
  }

  @override
  Future<void> close() async {
    closed = true;
    closes++;
  }
}

void main() {
  late MusicDatabase database;
  late _Verifier verifier;
  late MediaRelinkService service;

  setUp(() async {
    database = await MusicDatabase.openInMemory();
    verifier = _Verifier();
    service = MediaRelinkService(database: database, verifier: verifier);
    await database.upsertTracks([_missing, _target]);
    await database.setFavorite(_missing.id, true);
    await database.setFavorite(_target.id, true);
    final playlist = await database.createPlaylist('Restored playlist');
    await database.addTrackToPlaylist(playlist, _missing.id);
    await database.addTrackToPlaylist(playlist, _target.id);
    await database.recordPlayback(
      _missing.id,
      positionMs: 1000,
      incrementPlayCount: true,
    );
    await Future<void>.delayed(const Duration(milliseconds: 5));
    await database.recordPlayback(
      _target.id,
      positionMs: 2500,
      incrementPlayCount: true,
    );
  });

  tearDown(() async {
    await service.close();
    await database.close();
  });

  test(
    'verified confirmation migrates library links in one catalog change',
    () async {
      final before = await database.getCatalogSnapshot();
      final preview = await service.prepare(_missing, _target);
      expect(preview.catalogRevision, before.revision);
      expect(verifier.verifications, 1);
      expect(await database.getTrackById(_missing.id), isNotNull);

      await service.commit(preview);

      expect(verifier.rechecks, 1);
      expect(await database.getTrackById(_missing.id), isNull);
      expect((await database.getTrackById(_target.id))?.id, _target.id);
      expect(await database.getFavoriteIds(), {_target.id});
      final snapshot = await database.getBackupSnapshot();
      expect(
        snapshot.playlistItems
            .where((item) => item.playlistId == snapshot.playlists.single.id)
            .map((item) => item.trackId),
        [_target.id],
      );
      expect(snapshot.history.single.trackId, _target.id);
      expect(snapshot.history.single.lastPositionMs, 2500);
      expect(snapshot.history.single.playCount, 2);
      expect(snapshot.trackReferences, isEmpty);
      expect(
        (await database.getCatalogSnapshot()).revision,
        greaterThan(before.revision),
      );
      await expectLater(
        service.commit(preview),
        throwsA(isA<MediaRelinkException>()),
      );
    },
  );

  test(
    'stale catalog rejects commit and leaves all existing rows unchanged',
    () async {
      final preview = await service.prepare(_missing, _target);
      await database.upsertTracks([_target.copyWith(title: 'Changed title')]);

      await expectLater(
        service.commit(preview),
        throwsA(isA<BackupRestoreException>()),
      );

      expect(await database.getTrackById(_missing.id), isNotNull);
      expect((await database.getTrackById(_target.id))?.title, 'Changed title');
      expect(await database.getFavoriteIds(), {_missing.id, _target.id});
    },
  );

  test('preview cannot be forged, reused or committed after close', () async {
    final preview = await service.prepare(_missing, _target);
    await service.cancel(preview);
    await expectLater(
      service.commit(preview),
      throwsA(isA<MediaRelinkException>()),
    );

    final second = await service.prepare(_missing, _target);
    await service.commit(second);
    await expectLater(
      service.commit(second),
      throwsA(isA<MediaRelinkException>()),
    );
    expect(verifier.rechecks, 1);
  });
}
