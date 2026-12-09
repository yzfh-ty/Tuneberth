import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:tuneberth/core/storage/music_database.dart';
import 'package:tuneberth/core/storage/music_database_restore.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/library/domain/track_metadata_override.dart';

final _before = MusicTrack(
  id: 'offline:migration',
  sourceId: '115:source',
  sourceType: MusicSourceType.offline,
  title: 'Source title',
  filePath: p.join(Directory.systemTemp.path, 'offline_audio', 'copy.flac'),
  fileSize: 10,
  sha1: 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
  extension: 'flac',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late MusicDatabase db;
  late MusicTrack after;
  setUp(() async {
    db = await MusicDatabase.openInMemory();
    await db.upsertTracks([_before]);
    after = _before.copyWith(
      filePath: 'content://provider/tree/root/document/copy',
    );
  });
  tearDown(() => db.close());

  Future<BackupRestoreMaintenanceLease> lease() =>
      db.acquireBackupRestoreMaintenance(
        bootId: 'migration-test',
        connectionId: 'process-test',
        nonce: 'nonce',
      );

  test('exact maintenance relocation preserves source tags, user labels and associations', () async {
    await db.setFavorite(_before.id, true);
    final playlist = await db.createPlaylist('Saved');
    await db.addTrackToPlaylist(playlist, _before.id);
    await db.recordPlayback(
      _before.id,
      positionMs: 4321,
      incrementPlayCount: true,
    );
    final historyBefore = (await db.getBackupSnapshot()).history.single;
    await db.saveMetadataOverride(
      _before,
      null,
      TrackMetadataOverride(
        sha1: _before.sha1,
        byteSize: _before.fileSize,
        title: 'User title',
      ),
    );
    final held = await lease();
    final revision = await db.relocateOfflineMedia(
      before: [_before],
      after: [after],
      maintenanceLease: held,
    );
    final catalog = await db.getCatalogSnapshot();
    expect(catalog.revision, revision);
    expect(catalog.tracks.single.filePath, after.filePath);
    expect(catalog.tracks.single.title, _before.title);
    expect(catalog.metadataOverrides[_before.id]!.title, 'User title');
    expect(catalog.favoriteIds, contains(_before.id));
    expect(catalog.playlists.single.trackIds, [_before.id]);
    final historyAfter = (await db.getBackupSnapshot()).history.single;
    expect(historyAfter.trackId, historyBefore.trackId);
    expect(historyAfter.lastPositionMs, historyBefore.lastPositionMs);
    expect(historyAfter.playCount, historyBefore.playCount);
    expect(historyAfter.lastPlayedAtMillis, historyBefore.lastPlayedAtMillis);
    expect((await db.getBackupRestoreMaintenance()).activeLease, held);
    await expectLater(
      db.upsertTracks([after.copyWith(title: 'Forbidden')]),
      throwsA(anything),
    );
    await db.releaseBackupRestoreMaintenance(held);
  });

  test(
    'retry of the same before/after does not advance revision again',
    () async {
      final held = await lease();
      final first = await db.relocateOfflineMedia(
        before: [_before],
        after: [after],
        maintenanceLease: held,
      );
      final second = await db.relocateOfflineMedia(
        before: [_before],
        after: [after],
        maintenanceLease: held,
      );
      expect(second, first);
      expect((await db.getBackupRestoreMaintenance()).activeLease, held);
      await db.releaseBackupRestoreMaintenance(held);
    },
  );

  test('cold relocation cannot bypass a held maintenance capability', () async {
    final held = await lease();
    await expectLater(
      db.relocateOfflineMedia(before: [_before], after: [after]),
      throwsA(isA<BackupRestoreException>()),
    );
    expect((await db.getAllTracks()).single.filePath, _before.filePath);
    await db.releaseBackupRestoreMaintenance(held);
  });

  test(
    'changed content or source location rejects the whole migration',
    () async {
      await db.upsertTracks([
        _before.copyWith(sha1: 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb'),
      ]);
      final held = await lease();
      await expectLater(
        db.relocateOfflineMedia(
          before: [_before],
          after: [after],
          maintenanceLease: held,
        ),
        throwsA(isA<BackupRestoreException>()),
      );
      expect((await db.getAllTracks()).single.filePath, _before.filePath);
      expect((await db.getBackupRestoreMaintenance()).activeLease, held);
      await db.releaseBackupRestoreMaintenance(held);
    },
  );

  test(
    'unverified body and changed logical IDs cannot relocate offline rows',
    () async {
      await expectLater(
        db.relocateOfflineMedia(
          before: [_before],
          after: [after.copyWith(fileSize: 0, sha1: '')],
        ),
        throwsA(isA<BackupRestoreException>()),
      );
      await expectLater(
        db.relocateOfflineMedia(
          before: [_before],
          after: [after.copyWith(id: 'offline:other')],
        ),
        throwsA(isA<BackupRestoreException>()),
      );
      expect((await db.getAllTracks()).single.filePath, _before.filePath);
    },
  );

  test(
    'a stale later row preserves every source location and exact lease',
    () async {
      final other = _before.copyWith(
        id: 'offline:other',
        sourceId: '115:other',
        filePath: p.join(
          Directory.systemTemp.path,
          'offline_audio',
          'other.flac',
        ),
      );
      await db.upsertTracks([other.copyWith(fileSize: 11)]);
      final revision = (await db.getCatalogSnapshot()).revision;
      final held = await lease();
      await expectLater(
        db.relocateOfflineMedia(
          before: [_before, other],
          after: [
            after,
            other.copyWith(filePath: 'content://provider/document/other'),
          ],
          maintenanceLease: held,
        ),
        throwsA(isA<BackupRestoreException>()),
      );
      final catalog = await db.getCatalogSnapshot();
      expect(catalog.revision, revision);
      expect(
        catalog.tracks.singleWhere((t) => t.id == _before.id).filePath,
        _before.filePath,
      );
      expect(
        catalog.tracks.singleWhere((t) => t.id == other.id).filePath,
        other.filePath,
      );
      expect((await db.getBackupRestoreMaintenance()).activeLease, held);
      await db.releaseBackupRestoreMaintenance(held);
    },
  );

  test(
    'cold recovery can idempotently migrate from SAF back to private files',
    () async {
      await db.relocateOfflineMedia(before: [_before], after: [after]);
      final revision = await db.relocateOfflineMedia(
        before: [after],
        after: [_before],
      );
      expect(
        await db.relocateOfflineMedia(before: [after], after: [_before]),
        revision,
      );
      expect((await db.getAllTracks()).single.filePath, _before.filePath);
    },
  );
}
