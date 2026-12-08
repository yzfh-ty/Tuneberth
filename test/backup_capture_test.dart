import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:tuneberth/core/backup/backup_export_service.dart';
import 'package:tuneberth/core/backup/backup_archive.dart';
import 'package:tuneberth/core/backup/backup_restore_identity.dart';
import 'package:tuneberth/core/storage/app_preferences.dart';
import 'package:tuneberth/core/storage/music_database.dart';
import 'package:tuneberth/core/storage/music_database_restore.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/playback/domain/playback_session_snapshot.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory directory;
  late String path;
  final connections = <MusicDatabase>[];
  final rawConnections = <Database>[];

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    directory = await Directory.systemTemp.createTemp('tuneberth-capture-');
    path = p.join(directory.path, 'library.db');
  });

  tearDown(() async {
    for (final connection in rawConnections.reversed) {
      await connection.close();
    }
    rawConnections.clear();
    for (final connection in connections.reversed) {
      await connection.close();
    }
    connections.clear();
    await directory.delete(recursive: true);
  });

  Future<MusicDatabase> open() async {
    final db = await MusicDatabase.open(customPath: path);
    connections.add(db);
    return db;
  }

  Future<Database> raw() async {
    final db = await databaseFactoryFfi.openDatabase(
      path,
      options: OpenDatabaseOptions(singleInstance: false),
    );
    rawConnections.add(db);
    return db;
  }

  test(
    'origin survives reopens and is shared by independent engines',
    () async {
      final first = await open();
      final id = await first.getBackupLibraryId();
      expect(id, matches(RegExp(r'^[0-9a-f]{32}$')));
      final second = await open();
      expect(await second.getBackupLibraryId(), id);
      await first.close();
      connections.remove(first);
      final third = await open();
      expect(await third.getBackupLibraryId(), id);
      final separate = await MusicDatabase.openInMemory();
      connections.add(separate);
      expect(await separate.getBackupLibraryId(), isNot(id));
    },
  );

  test(
    'v4 upgrade adds origin without changing catalog or associations',
    () async {
      final previous = await open();
      await previous.upsertTracks(const [
        MusicTrack(
          id: 'local:kept',
          sourceId: '/kept.flac',
          sourceType: MusicSourceType.local,
          title: '保留曲目',
        ),
      ]);
      await previous.setFavorite('local:kept', true);
      final playlistId = await previous.createPlaylist('原歌单');
      await previous.addTracksToPlaylist(playlistId, ['local:kept']);
      final before = await previous.getBackupSnapshot();
      await previous.close();
      connections.remove(previous);
      final old = await raw();
      // Reconstruct the previous schema, rather than only lowering its
      // user_version while leaving newer columns and triggers installed.
      final fences = await old.rawQuery(
        "SELECT name FROM sqlite_master WHERE type = 'trigger' AND name LIKE 'restore_fence_%'",
      );
      for (final row in fences) {
        await old.execute('DROP TRIGGER ${row['name']}');
      }
      for (final table in [
        'track_metadata_override',
        'backup_restore_maintenance',
        'backup_restore_maintenance_nonce',
        'backup_restore_maintenance_state',
        'backup_restore_pending',
        'backup_restore_receipt',
        'backup_playlist_origin',
        'restored_identity_reservation',
        'restored_track_reference',
      ]) {
        await old.execute('DROP TABLE $table');
      }
      await old.execute(
        'ALTER TABLE music_track DROP COLUMN restored_origin_json',
      );
      await old.execute('ALTER TABLE music_track DROP COLUMN duration_micros');
      await old.execute('DROP TABLE backup_origin');
      await old.execute('PRAGMA user_version = 4');
      expect(
        await old.query(
          'sqlite_master',
          where: 'name = ? OR tbl_name = ?',
          whereArgs: ['track_metadata_override', 'track_metadata_override'],
        ),
        isEmpty,
      );
      await old.close();
      rawConnections.remove(old);
      final upgraded = await open();
      final after = await upgraded.getBackupSnapshot();
      expect(after.catalogRevision, before.catalogRevision);
      expect(after.localRevision, before.localRevision);
      expect(after.metadataOverrides, isEmpty);
      expect(after.tracks.single.track.title, '保留曲目');
      expect(after.favorites.single.trackId, 'local:kept');
      expect(after.playlists.single.id, playlistId);
      expect(after.playlistItems.single.trackId, 'local:kept');
      final id = await upgraded.getBackupLibraryId();
      expect(await (await open()).getBackupLibraryId(), id);
      expect(
        (await (await raw()).rawQuery('PRAGMA user_version')).single.values,
        [9],
      );
    },
  );

  test('missing origin fails without assigning a replacement', () async {
    final db = await open();
    final sql = await raw();
    await sql.delete('backup_origin');
    await expectLater(db.getBackupLibraryId(), throwsStateError);
    expect(await sql.query('backup_origin'), isEmpty);
  });

  test('capture adds unknown references for trackless settings without writing SQLite', () async {
    final db = await open();
    final preferences = await AppPreferences.load();
    await preferences.setPlaybackSession(
      PlaybackSessionSnapshot(
        queueIds: ['missing:a', 'missing:b', 'missing:a'],
        currentIndex: 2,
        position: const Duration(microseconds: 1234567),
        nextUpIds: ['missing:b'],
        shuffle: PlaybackShuffleSnapshot(
          historyIds: ['missing:a', 'missing:b', 'missing:a'],
          cursor: 2,
          remainingIds: ['missing:b'],
        ),
      ),
    );
    await preferences.setLyricOffset(
      'missing:offset',
      const Duration(milliseconds: 123),
    );
    final before = await db.getBackupSnapshot();
    final captured = await BackupExportService(
      database: db,
      preferences: preferences,
    ).capture();
    expect(captured.database.tracks, isEmpty);
    expect(captured.database.trackReferences.keys.toSet(), {
      'missing:a',
      'missing:b',
      'missing:offset',
    });
    for (final entry in captured.database.trackReferences.entries) {
      expect(
        entry.value,
        RestoredTrackReference(
          libraryId: captured.sourceLibraryId,
          trackId: entry.key,
        ),
      );
      expect(entry.value.knownOrigin, isNull);
    }
    const codec = BackupArchiveCodec();
    expect(
      codec.decode(codec.encode(captured)).database.trackReferences,
      captured.database.trackReferences,
    );
    final after = await db.getBackupSnapshot();
    expect(after.catalogRevision, before.catalogRevision);
    expect(after.localRevision, before.localRevision);
    expect(after.trackReferences, isEmpty);
  });

  test('corrupt origin fails without exposing its raw stored value', () async {
    final db = await open();
    final sql = await raw();
    await sql.execute('PRAGMA ignore_check_constraints = ON');
    await sql.update('backup_origin', {'library_id': 'private-invalid-origin'});
    await expectLater(
      db.getBackupLibraryId(),
      throwsA(
        isA<StateError>().having(
          (error) => error.toString(),
          'safe message',
          isNot(contains('private-invalid-origin')),
        ),
      ),
    );
    expect(
      (await sql.query('backup_origin')).single['library_id'],
      'private-invalid-origin',
    );
  });

  test(
    'capture combines persistent logical settings and full database',
    () async {
      final db = await open();
      final preferences = await AppPreferences.load();
      await preferences.setVolume(0.4);
      await db.upsertTracks(const [
        MusicTrack(
          id: 'local:a',
          sourceId: '/a.flac',
          sourceType: MusicSourceType.local,
          title: '快照',
        ),
      ]);
      await db.createPlaylist('空歌单');
      final capture = await BackupExportService(
        database: db,
        preferences: preferences,
        clock: () => DateTime.fromMillisecondsSinceEpoch(123456),
      ).capture();
      expect(capture.sourceLibraryId, await db.getBackupLibraryId());
      expect(capture.createdAtMillis, 123456);
      expect(capture.preferences.volume, 0.4);
      expect(capture.database.tracks.single.track.title, '快照');
      expect(capture.database.playlists.single.name, '空歌单');
      await preferences.setVolume(0.6);
      await db.createPlaylist('后来的歌单');
      expect(capture.preferences.volume, 0.4);
      expect(capture.database.playlists, hasLength(1));
    },
  );

  test(
    'independent maintenance reservation blocks capture until release',
    () async {
      final db = await open();
      final other = await open();
      final preferences = await AppPreferences.load();
      final exporter = BackupExportService(
        database: db,
        preferences: preferences,
      );
      final before = await exporter.capture();
      final lease = await other.acquireBackupRestoreMaintenance(
        bootId: 'capture-boot',
        connectionId: 'other-engine',
        nonce: 'capture-maintenance',
      );
      expect(await other.getPendingBackupRestore(), isNull);
      await expectLater(
        exporter.capture(),
        throwsA(isA<BackupRestoreException>()),
      );
      // Diagnostic snapshots remain readable; only public portable capture is
      // refused, including the reservation-only interval before a merge.
      expect(
        (await db.getBackupSnapshot()).catalogRevision,
        before.database.catalogRevision,
      );
      await other.releaseBackupRestoreMaintenance(lease);
      final after = await exporter.capture();
      expect(after.database.catalogRevision, before.database.catalogRevision);
      expect(after.database.localRevision, before.database.localRevision);
      expect(after.sourceLibraryId, before.sourceLibraryId);
    },
  );
}
