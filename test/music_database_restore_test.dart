import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:tuneberth/core/backup/backup_restore_identity.dart';
import 'package:tuneberth/core/storage/music_database.dart';
import 'package:tuneberth/core/storage/music_database_restore.dart';
import 'package:tuneberth/core/storage/music_database_snapshot.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';

const _origin = '11111111111111111111111111111111';
const _secondOrigin = '22222222222222222222222222222222';
String _digest(String character) => List.filled(64, character).join();
const _track = MusicTrack(
  id: '115:one',
  sourceId: 'one',
  sourceType: MusicSourceType.cloud115,
  title: '保留完整元数据',
  artist: '作者',
  lyrics: '[00:00.01]歌词',
  filePath: '/old/music.flac',
  duration: Duration(microseconds: 1234567),
);

MusicDatabaseBackupSnapshot _incoming({
  List<MusicTrack> tracks = const [_track],
  List<BackupPlaylistItemRecord>? items,
  List<BackupPlaylistRecord>? playlists,
  List<BackupHistoryRecord>? history,
  List<BackupPlaylistOriginTombstone> tombstones = const [],
}) => MusicDatabaseBackupSnapshot(
  catalogRevision: 8,
  localRevision: 4,
  tracks: [
    for (final track in tracks)
      BackupTrackRecord(track: track, updatedAtMillis: 111),
  ],
  favorites: [
    if (tracks.isNotEmpty)
      BackupFavoriteRecord(trackId: tracks.first.id, createdAtMillis: 10),
  ],
  playlists:
      playlists ??
      const [
        BackupPlaylistRecord(
          id: 9,
          name: '原歌单',
          createdAtMillis: 12,
          updatedAtMillis: 13,
        ),
        BackupPlaylistRecord(
          id: 10,
          name: '空歌单',
          createdAtMillis: 14,
          updatedAtMillis: 15,
        ),
      ],
  playlistItems:
      items ??
      [
        if (tracks.isNotEmpty)
          BackupPlaylistItemRecord(
            playlistId: 9,
            trackId: tracks.first.id,
            position: 99,
          ),
      ],
  history:
      history ??
      [
        if (tracks.isNotEmpty)
          BackupHistoryRecord(
            trackId: tracks.first.id,
            lastPositionMs: 123,
            playCount: 8,
            lastPlayedAtMillis: 100,
          ),
      ],
  localRoots: const ['/old/unauthorized'],
  reservedIdentityIds: const {'deleted-opaque-id'},
  restoredPlaylistTombstones: tombstones,
);

void main() {
  late Directory directory;
  late String path;
  late MusicDatabase database;
  late MusicDatabase other;
  late Database raw;
  var nonce = 0;
  setUp(() async {
    directory = await Directory.systemTemp.createTemp('tuneberth-restore-db-');
    path = p.join(directory.path, 'library.db');
    database = await MusicDatabase.open(customPath: path);
    other = await MusicDatabase.open(customPath: path);
    raw = await databaseFactoryFfi.openDatabase(
      path,
      options: OpenDatabaseOptions(
        singleInstance: false,
        onConfigure: (db) => db.execute('PRAGMA foreign_keys = ON'),
      ),
    );
  });
  tearDown(() async {
    await raw.close();
    await other.close();
    await database.close();
    await directory.delete(recursive: true);
  });

  Future<BackupRestoreDatabaseRequest> request({
    String character = 'a',
    MusicDatabaseBackupSnapshot? incoming,
    String library = _origin,
    MusicDatabaseBackupSnapshot? expected,
  }) async {
    final snapshot = expected ?? await database.getBackupSnapshot();
    final active = (await database.getBackupRestoreMaintenance()).activeLease;
    final lease =
        active ??
        await database.acquireBackupRestoreMaintenance(
          bootId: 'test-boot',
          connectionId: 'test-connection',
          nonce: 'n${nonce++}',
        );
    return BackupRestoreDatabaseRequest(
      archiveDigest: _digest(character),
      sourceLibraryId: library,
      incoming: incoming ?? _incoming(),
      expectedCatalogRevision: snapshot.catalogRevision,
      expectedLocalRevision: snapshot.localRevision,
      preferencesPayload: '{"deterministic":"target"}',
      maintenanceLease: lease,
    );
  }

  Future<void> complete(String digest, {MusicDatabase? connection}) async {
    final db = connection ?? database;
    final lease = (await db.getBackupRestoreMaintenance()).activeLease!;
    await db.completeBackupRestore(digest, maintenanceLease: lease);
    await db.releaseBackupRestoreMaintenance(lease);
  }

  test('merge preserves full metadata, timestamps, sparse positions, empty playlists and source isolation', () async {
    await database.setLocalSources(['/current']);
    await database.upsertTracks([_track.copyWith(title: '当前账户同ID曲目')]);
    final destinationOrigin = await database.getBackupLibraryId();
    final before = await database.getBackupSnapshot();
    final receipt = await database.commitBackupRestore(await request());
    final importedId = backupRestoredTrackId(_origin, _track.id);
    expect(receipt.addedTracks, 1);
    expect(receipt.addedPlaylists, 2);
    expect(receipt.preferencesPending, true);
    final imported = (await database.getTrackById(importedId))!;
    expect(imported.needsRelink, true);
    expect(imported.duration, _track.duration);
    expect(imported.filePath, _track.filePath);
    expect(imported.lyrics, _track.lyrics);
    expect(imported.restoredFrom!.trackId, _track.id);
    expect((await database.getTrackById(_track.id))!.title, '当前账户同ID曲目');
    expect(await database.getBackupLibraryId(), destinationOrigin);
    final after = await database.getBackupSnapshot();
    expect(after.localRoots, ['/current']);
    expect(after.localRevision, before.localRevision);
    expect(after.reservedIdentityIds, isEmpty);
    expect(
      after.restoredIdentityReservations.single.trackId,
      'deleted-opaque-id',
    );
    expect(
      after.tracks
          .firstWhere((row) => row.track.id == importedId)
          .updatedAtMillis,
      111,
    );
    expect(after.favorites.single.createdAtMillis, 10);
    expect(after.playlists.length, 2);
    expect(
      after.playlists.every((row) => row.originLibraryId == _origin),
      true,
    );
    expect(after.playlistItems.single.position, 99);
    expect(after.history.single.playCount, 8);
    expect(after.history.single.lastPlayedAtMillis, 100);
    expect(
      (await database.getPendingBackupRestore())!.preferencesPayload,
      '{"deterministic":"target"}',
    );
  });

  test('durable pending journal fences every other connection until explicit completion', () async {
    final receipt = await database.commitBackupRestore(await request());
    final imported = backupRestoredTrackId(_origin, _track.id);
    final playlist = (await other.getPlaylists()).first.id;
    await expectLater(
      other.upsertTracks([_track]),
      throwsA(isA<DatabaseException>()),
    );
    await expectLater(
      other.setFavorite(imported, false),
      throwsA(isA<DatabaseException>()),
    );
    await expectLater(
      other.renamePlaylist(playlist, '不能写入'),
      throwsA(isA<DatabaseException>()),
    );
    await expectLater(
      other.recordPlayback(imported, incrementPlayCount: true),
      throwsA(isA<DatabaseException>()),
    );
    await expectLater(
      other.setLocalSources(['/blocked']),
      throwsA(isA<DatabaseException>()),
    );
    final restarted = await MusicDatabase.open(customPath: path);
    try {
      expect(
        (await restarted.getPendingBackupRestore())!.receipt.archiveDigest,
        receipt.archiveDigest,
      );
      await expectLater(
        restarted.clearHistory(),
        throwsA(isA<DatabaseException>()),
      );
      await complete(receipt.archiveDigest, connection: restarted);
      expect(await restarted.getPendingBackupRestore(), isNull);
      await other.setFavorite(imported, false);
      expect(await other.getFavoriteIds(), isEmpty);
    } finally {
      await restarted.close();
    }
  });

  for (final changed in ['catalog', 'local']) {
    test(
      'stale $changed revision rejects without data or journal writes',
      () async {
        final expected = await database.getBackupSnapshot();
        if (changed == 'catalog') {
          await other.createPlaylist('同时写入');
        } else {
          await other.setLocalSources(['/changed']);
        }
        final plan = await request(expected: expected);
        final before = await database.getBackupSnapshot();
        await expectLater(
          database.commitBackupRestore(plan),
          throwsA(
            isA<BackupRestoreException>().having((e) => e.stale, 'stale', true),
          ),
        );
        final after = await database.getBackupSnapshot();
        expect(after.catalogRevision, before.catalogRevision);
        expect(after.localRevision, before.localRevision);
        expect(await database.getPendingBackupRestore(), isNull);
        expect(
          await database.getBackupRestoreReceipt(plan.archiveDigest),
          isNull,
        );
      },
    );
  }

  test(
    'duplicate receipt precedes stale revisions and never merges twice',
    () async {
      final plan = await request();
      await database.commitBackupRestore(plan);
      await complete(plan.archiveDigest);
      await database.renamePlaylist(
        (await database.getPlaylists()).first.id,
        '用户的新名称',
      );
      final revision = await database.getCatalogRevision();
      final repeated = await other.commitBackupRestore(await request());
      expect(repeated.preferencesPending, false);
      expect(await database.getCatalogRevision(), revision);
      expect(
        (await database.getPlaylists()).any((p) => p.name == '用户的新名称'),
        true,
      );
      expect((await database.getBackupSnapshot()).history.single.playCount, 8);
    },
  );

  test(
    'an error late in merge rolls back all rows, revisions and receipts',
    () async {
      await raw.execute('''CREATE TRIGGER injected_restore_failure BEFORE INSERT ON backup_restore_pending
      BEGIN SELECT RAISE(ABORT, 'injected'); END''');
      final before = await database.getBackupSnapshot();
      await expectLater(
        database.commitBackupRestore(await request()),
        throwsA(isA<DatabaseException>()),
      );
      final after = await database.getBackupSnapshot();
      expect(after.catalogRevision, before.catalogRevision);
      expect(after.tracks, isEmpty);
      expect(after.playlists, isEmpty);
      expect(after.restoredIdentityReservations, isEmpty);
      expect(await database.getPendingBackupRestore(), isNull);
      expect(await database.getBackupRestoreReceipt(_digest('a')), isNull);
    },
  );

  test('ordinary source rescans cannot delete imported associations', () async {
    await database.commitBackupRestore(await request());
    await complete(_digest('a'));
    for (final source in [
      MusicSourceType.cloud115,
      MusicSourceType.local,
      MusicSourceType.offline,
    ]) {
      await other.syncTracksForSource(source, []);
    }
    final snapshot = await database.getBackupSnapshot();
    expect(snapshot.tracks.single.track.sourceType, MusicSourceType.unresolved);
    expect(snapshot.favorites.length, 1);
    expect(snapshot.playlistItems.length, 1);
    expect(snapshot.history.single.playCount, 8);
  });

  test(
    'later archives preserve local history and append only new playlist items',
    () async {
      await database.commitBackupRestore(await request());
      await complete(_digest('a'));
      final imported = backupRestoredTrackId(_origin, _track.id);
      await raw.update(
        'play_history',
        {'play_count': 20, 'last_position_ms': 777, 'last_played_at': 1000},
        where: 'track_id = ?',
        whereArgs: [imported],
      );
      final nextTrack = _track.copyWith(id: '115:two', sourceId: 'two');
      final next = _incoming(
        tracks: [_track, nextTrack],
        items: [
          const BackupPlaylistItemRecord(
            playlistId: 9,
            trackId: '115:one',
            position: 99,
          ),
          const BackupPlaylistItemRecord(
            playlistId: 9,
            trackId: '115:two',
            position: -8,
          ),
        ],
      );
      final result = await database.commitBackupRestore(
        await request(character: 'b', incoming: next),
      );
      expect(result.addedTracks, 1);
      expect(result.addedPlaylists, 0);
      final snapshot = await database.getBackupSnapshot();
      expect(snapshot.history.single.playCount, 20);
      expect(snapshot.history.single.lastPositionMs, 777);
      expect(snapshot.playlistItems.map((item) => item.position), [99, 100]);
    },
  );

  test(
    'playlist append overflow fails atomically instead of wrapping to front',
    () async {
      final first = _incoming(
        items: [
          const BackupPlaylistItemRecord(
            playlistId: 9,
            trackId: '115:one',
            position: 0x7fffffffffffffff,
          ),
        ],
      );
      await database.commitBackupRestore(await request(incoming: first));
      await complete(_digest('a'));
      final before = await database.getCatalogRevision();
      final next = _incoming(
        tracks: [
          _track,
          _track.copyWith(id: '115:two'),
        ],
        items: [
          const BackupPlaylistItemRecord(
            playlistId: 9,
            trackId: '115:one',
            position: 0,
          ),
          const BackupPlaylistItemRecord(
            playlistId: 9,
            trackId: '115:two',
            position: 1,
          ),
        ],
      );
      await expectLater(
        database.commitBackupRestore(
          await request(character: 'b', incoming: next),
        ),
        throwsA(isA<BackupRestoreException>()),
      );
      expect(await database.getCatalogRevision(), before);
      expect((await database.getAllTracks()).length, 1);
      expect(await database.getBackupRestoreReceipt(_digest('b')), isNull);
    },
  );

  test('rebackup flattens track, playlist and reservation origins and preserves deletion tombstones', () async {
    await database.commitBackupRestore(await request());
    await complete(_digest('a'));
    final importedPlaylist = (await database.getBackupSnapshot()).playlists
        .firstWhere((row) => row.originPlaylistId == 10);
    await database.deletePlaylist(importedPlaylist.id);
    final snapshot = await database.getBackupSnapshot();
    expect(snapshot.restoredPlaylistTombstones.single.playlistId, 10);
    final destination = await MusicDatabase.openInMemory();
    try {
      final initial = await destination.getBackupSnapshot();
      final lease = await destination.acquireBackupRestoreMaintenance(
        bootId: 'test-boot',
        connectionId: 'destination',
        nonce: 'first',
      );
      await destination.commitBackupRestore(
        BackupRestoreDatabaseRequest(
          archiveDigest: _digest('b'),
          sourceLibraryId: _secondOrigin,
          incoming: snapshot,
          expectedCatalogRevision: initial.catalogRevision,
          expectedLocalRevision: initial.localRevision,
          preferencesPayload: '{}',
          maintenanceLease: lease,
        ),
      );
      await destination.completeBackupRestore(
        _digest('b'),
        maintenanceLease: lease,
      );
      final after = await destination.getBackupSnapshot();
      expect(
        after.tracks.single.track.id,
        backupRestoredTrackId(_origin, _track.id),
      );
      expect(after.restoredIdentityReservations.single.libraryId, _origin);
      expect(after.playlists.single.originLibraryId, _origin);
      final originalAgain = BackupRestoreDatabaseRequest(
        archiveDigest: _digest('c'),
        sourceLibraryId: _origin,
        incoming: _incoming(),
        expectedCatalogRevision: after.catalogRevision,
        expectedLocalRevision: after.localRevision,
        preferencesPayload: '{}',
        maintenanceLease: lease,
      );
      final receipt = await destination.commitBackupRestore(originalAgain);
      expect(receipt.addedTracks, 0);
      expect(receipt.addedPlaylists, 0);
      expect((await destination.getPlaylists()).length, 1);
    } finally {
      await destination.close();
    }
  });

  test('duration null, zero and submillisecond values survive SQLite snapshot exactly', () async {
    await database.upsertTracks([
      _track.copyWith(id: 'null', clearDuration: true),
      _track.copyWith(id: 'zero', duration: Duration.zero),
      _track.copyWith(id: 'micro', duration: const Duration(microseconds: 999)),
    ]);
    final snapshot = await database.getBackupSnapshot();
    expect(
      snapshot.tracks.singleWhere((r) => r.track.id == 'null').track.duration,
      isNull,
    );
    expect(
      snapshot.tracks.singleWhere((r) => r.track.id == 'zero').track.duration,
      Duration.zero,
    );
    expect(
      snapshot.tracks.singleWhere((r) => r.track.id == 'micro').track.duration,
      const Duration(microseconds: 999),
    );
  });

  test('raw and restored aliases merge one canonical song and union same-origin playlists', () async {
    final canonicalId = backupRestoredTrackId(_origin, _track.id);
    final alias = _track.copyWith(
      id: canonicalId,
      sourceType: MusicSourceType.unresolved,
      title: '较新的已恢复元数据',
      restoredFrom: const RestoredTrackOrigin(
        libraryId: _origin,
        trackId: '115:one',
        sourceType: MusicSourceType.cloud115,
      ),
    );
    final second = _track.copyWith(id: '115:two', title: '歌单并集的另一首');
    final incoming = MusicDatabaseBackupSnapshot(
      catalogRevision: 40,
      localRevision: 3,
      tracks: [
        const BackupTrackRecord(track: _track, updatedAtMillis: 100),
        BackupTrackRecord(track: alias, updatedAtMillis: 400),
        BackupTrackRecord(track: second, updatedAtMillis: 200),
      ],
      favorites: [
        const BackupFavoriteRecord(trackId: '115:one', createdAtMillis: 50),
        BackupFavoriteRecord(trackId: canonicalId, createdAtMillis: 20),
        const BackupFavoriteRecord(trackId: '115:two', createdAtMillis: 30),
      ],
      playlists: const [
        BackupPlaylistRecord(
          id: 9,
          name: '原始歌单',
          createdAtMillis: 10,
          updatedAtMillis: 11,
        ),
        BackupPlaylistRecord(
          id: 90,
          name: '再次备份中的同源歌单',
          createdAtMillis: 12,
          updatedAtMillis: 13,
          originLibraryId: _origin,
          originPlaylistId: 9,
        ),
      ],
      playlistItems: [
        const BackupPlaylistItemRecord(
          playlistId: 9,
          trackId: '115:one',
          position: 99,
        ),
        BackupPlaylistItemRecord(
          playlistId: 90,
          trackId: canonicalId,
          position: 10,
        ),
        const BackupPlaylistItemRecord(
          playlistId: 90,
          trackId: '115:two',
          position: 300,
        ),
      ],
      history: [
        const BackupHistoryRecord(
          trackId: '115:one',
          lastPositionMs: 111,
          playCount: 12,
          lastPlayedAtMillis: 200,
        ),
        BackupHistoryRecord(
          trackId: canonicalId,
          lastPositionMs: 222,
          playCount: 9,
          lastPlayedAtMillis: 300,
        ),
      ],
      localRoots: null,
      reservedIdentityIds: const [],
    );

    final receipt = await database.commitBackupRestore(
      await request(incoming: incoming),
    );
    expect(receipt.addedTracks, 2);
    expect(receipt.addedPlaylists, 1);
    final snapshot = await database.getBackupSnapshot();
    expect(snapshot.tracks.length, 2);
    final canonical = snapshot.tracks.singleWhere(
      (row) => row.track.id == canonicalId,
    );
    expect(canonical.track.sourceType, MusicSourceType.unresolved);
    expect(canonical.track.title, '较新的已恢复元数据');
    expect(canonical.updatedAtMillis, 400);
    expect(canonical.track.restoredFrom, alias.restoredFrom);
    expect(await database.getTrackById('115:one'), isNull);
    expect(snapshot.favorites.length, 2);
    expect(
      snapshot.favorites
          .singleWhere((row) => row.trackId == canonicalId)
          .createdAtMillis,
      20,
    );
    final playlist = snapshot.playlists.single;
    expect(playlist.originLibraryId, _origin);
    expect(playlist.originPlaylistId, 9);
    expect(snapshot.playlistItems.map((row) => row.trackId).toSet(), {
      canonicalId,
      backupRestoredTrackId(_origin, second.id),
    });
    expect(snapshot.playlistItems.length, 2);
    expect(snapshot.history.single.trackId, canonicalId);
    expect(snapshot.history.single.playCount, 12);
    expect(snapshot.history.single.lastPlayedAtMillis, 300);
    expect(snapshot.history.single.lastPositionMs, 222);
  });

  test(
    'real version 5 schema migrates without changing revisions or associations',
    () async {
      final migrationPath = p.join(directory.path, 'version-five.db');
      final legacyTrack = _track.copyWith(
        id: 'local:legacy-pinned',
        sourceId: 'local-source',
        sourceType: MusicSourceType.local,
        filePath: p.join(directory.path, 'legacy.flac'),
        duration: const Duration(milliseconds: 654321),
        localIdentityPinned: true,
      );
      final fixture = await MusicDatabase.open(customPath: migrationPath);
      late MusicDatabaseBackupSnapshot before;
      late String libraryId;
      late int playlistId;
      try {
        await fixture.setLocalSources([directory.path]);
        await fixture.upsertTracks([legacyTrack]);
        await fixture.setFavorite(legacyTrack.id, true);
        playlistId = await fixture.createPlaylistWithTracks('旧版关联歌单', [
          legacyTrack.id,
        ]);
        await fixture.recordPlayback(
          legacyTrack.id,
          positionMs: 789,
          incrementPlayCount: true,
        );
        before = await fixture.getBackupSnapshot();
        libraryId = await fixture.getBackupLibraryId();
      } finally {
        await fixture.close();
      }

      const restoreTables = {
        'backup_restore_receipt',
        'backup_restore_pending',
        'backup_playlist_origin',
        'restored_identity_reservation',
        'restored_track_reference',
        'backup_restore_maintenance',
        'backup_restore_maintenance_state',
        'backup_restore_maintenance_nonce',
      };
      final oldSchema = await databaseFactoryFfi.openDatabase(
        migrationPath,
        options: OpenDatabaseOptions(singleInstance: false),
      );
      try {
        // Construct an actual pre-v6 schema, rather than only lowering its
        // version while leaving the new tables/columns in place.
        final triggers = await oldSchema.query(
          'sqlite_master',
          columns: ['name'],
          where: "type = 'trigger' AND name LIKE 'restore_fence_%'",
        );
        expect(triggers.length, 33);
        for (final trigger in triggers) {
          final name = (trigger['name'] as String).replaceAll('"', '""');
          await oldSchema.execute('DROP TRIGGER "$name"');
        }
        await oldSchema.execute('DROP TABLE track_metadata_override');
        await oldSchema.execute('DROP TABLE backup_restore_pending');
        await oldSchema.execute('DROP TABLE backup_restore_receipt');
        await oldSchema.execute('DROP TABLE backup_playlist_origin');
        await oldSchema.execute('DROP TABLE restored_identity_reservation');
        await oldSchema.execute('DROP TABLE restored_track_reference');
        await oldSchema.execute('DROP TABLE backup_restore_maintenance');
        await oldSchema.execute('DROP TABLE backup_restore_maintenance_state');
        await oldSchema.execute('DROP TABLE backup_restore_maintenance_nonce');
        await oldSchema.execute(
          'ALTER TABLE music_track DROP COLUMN restored_origin_json',
        );
        await oldSchema.execute(
          'ALTER TABLE music_track DROP COLUMN duration_micros',
        );
        await oldSchema.setVersion(5);
        expect(await oldSchema.getVersion(), 5);
        final oldColumns = await oldSchema.rawQuery(
          'PRAGMA table_info(music_track)',
        );
        expect(
          oldColumns.map((row) => row['name']),
          isNot(contains('restored_origin_json')),
        );
        expect(
          oldColumns.map((row) => row['name']),
          isNot(contains('duration_micros')),
        );
        final oldTables = await oldSchema.query(
          'sqlite_master',
          columns: ['name'],
          where: "type = 'table'",
        );
        expect(
          oldTables
              .map((row) => row['name'])
              .toSet()
              .intersection(restoreTables),
          isEmpty,
        );
      } finally {
        await oldSchema.close();
      }

      final migrated = await MusicDatabase.open(customPath: migrationPath);
      try {
        final after = await migrated.getBackupSnapshot();
        expect(after.catalogRevision, before.catalogRevision);
        expect(after.localRevision, before.localRevision);
        expect(await migrated.getBackupLibraryId(), libraryId);
        expect(after.localRoots, before.localRoots);
        expect(after.reservedIdentityIds, {legacyTrack.id});
        expect(after.tracks.single.track.duration, legacyTrack.duration);
        expect(after.tracks.single.track.filePath, legacyTrack.filePath);
        expect(after.tracks.single.track.title, legacyTrack.title);
        expect(after.tracks.single.track.lyrics, legacyTrack.lyrics);
        expect(after.tracks.single.track.localIdentityPinned, true);
        expect(
          after.tracks.single.updatedAtMillis,
          before.tracks.single.updatedAtMillis,
        );
        expect(after.favorites.single.trackId, legacyTrack.id);
        expect(
          after.favorites.single.createdAtMillis,
          before.favorites.single.createdAtMillis,
        );
        expect(after.playlists.single.id, playlistId);
        expect(after.playlists.single.name, '旧版关联歌单');
        expect(
          after.playlists.single.createdAtMillis,
          before.playlists.single.createdAtMillis,
        );
        expect(
          after.playlists.single.updatedAtMillis,
          before.playlists.single.updatedAtMillis,
        );
        expect(after.playlistItems.single.playlistId, playlistId);
        expect(after.playlistItems.single.trackId, legacyTrack.id);
        expect(after.playlistItems.single.position, 0);
        expect(after.history.single.trackId, legacyTrack.id);
        expect(after.history.single.lastPositionMs, 789);
        expect(after.history.single.playCount, 1);
        expect(
          after.history.single.lastPlayedAtMillis,
          before.history.single.lastPlayedAtMillis,
        );
        expect(await migrated.getPendingBackupRestore(), isNull);
        expect(after.restoredIdentityReservations, isEmpty);
        expect(after.restoredPlaylistTombstones, isEmpty);

        final inspection = await databaseFactoryFfi.openDatabase(
          migrationPath,
          options: OpenDatabaseOptions(singleInstance: false),
        );
        try {
          expect(await inspection.getVersion(), 9);
          final restoredTables = await inspection.query(
            'sqlite_master',
            columns: ['name'],
            where: "type = 'table'",
          );
          expect(
            restoredTables
                .map((row) => row['name'])
                .toSet()
                .containsAll(restoreTables),
            true,
          );
          expect(
            (await inspection.query(
              'sqlite_master',
              where: "type = 'trigger' AND name LIKE 'restore_fence_%'",
            )).length,
            33,
          );
          final stored = (await inspection.query('music_track')).single;
          expect(stored['duration_ms'], 654321);
          expect(stored['duration_micros'], isNull);
          expect(stored['restored_origin_json'], isNull);
        } finally {
          await inspection.close();
        }
      } finally {
        await migrated.close();
      }
    },
  );
}
