import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:tuneberth/core/storage/music_database.dart';

void main() {
  test('v1 upgrades add precise fingerprints and preserve all library relationships', () async {
    sqfliteFfiInit();
    final directory = await Directory.systemTemp.createTemp('tuneberth_db_v1_');
    addTearDown(() => directory.delete(recursive: true));
    final path = p.join(directory.path, 'library.db');
    final old = await databaseFactoryFfi.openDatabase(
      path,
      options: OpenDatabaseOptions(version: 1, onCreate: _createVersionOne),
    );
    await old.insert('music_track', {
      'id': 'local:saved',
      'source_id': '/music',
      'source_type': 'local',
      'title': 'Saved local',
      'modified_at': 1730000000,
      'sha1': 'existing-sha',
      'file_path': '/music/Saved.flac',
      'updated_at': 1,
    });
    await old.insert('music_track', {
      'id': '115:saved',
      'source_id': 'saved',
      'source_type': 'cloud115',
      'title': 'Saved cloud',
      'modified_at': 1730000001,
      'updated_at': 1,
    });
    await old.insert('favorite', {'track_id': 'local:saved', 'created_at': 1});
    final playlistId = await old.insert('playlist', {
      'name': 'Saved order',
      'created_at': 1,
      'updated_at': 1,
    });
    await old.insert('playlist_item', {
      'playlist_id': playlistId,
      'track_id': '115:saved',
      'position': 0,
    });
    await old.insert('playlist_item', {
      'playlist_id': playlistId,
      'track_id': 'local:saved',
      'position': 1,
    });
    await old.insert('play_history', {
      'track_id': 'local:saved',
      'last_position_ms': 42000,
      'play_count': 3,
      'last_played_at': 1,
    });
    await old.close();

    var database = await MusicDatabase.open(customPath: path);
    addTearDown(() => database.close());
    var local = (await database.getTrackById('local:saved'))!;
    expect(local.fileModifiedMicros, 0);
    expect(local.modifiedAt, 1730000000);
    expect(local.sha1, 'existing-sha');
    expect(await database.getFavoriteIds(), {'local:saved'});
    expect((await database.getPlaylists()).single.trackIds, [
      '115:saved',
      'local:saved',
    ]);
    expect((await database.getRecentHistory()).single.playCount, 3);
    expect(await database.getLastPositionMs('local:saved'), 42000);

    await database.upsertTracks([
      local.copyWith(fileModifiedMicros: 1730000000123456),
    ]);
    await database.close();
    database = await MusicDatabase.open(customPath: path);
    local = (await database.getTrackById('local:saved'))!;
    expect(local.fileModifiedMicros, 1730000000123456);
    expect(local.modifiedAt, 1730000000);
    expect((await database.getTrackById('115:saved'))!.fileModifiedMicros, 0);
    expect(await database.getFavoriteIds(), {'local:saved'});
    expect((await database.getPlaylists()).single.trackIds, [
      '115:saved',
      'local:saved',
    ]);
    expect((await database.getRecentHistory()).single.playCount, 3);

    final inspected = await databaseFactoryFfi.openDatabase(
      path,
      options: OpenDatabaseOptions(singleInstance: false),
    );
    try {
      expect(await inspected.getVersion(), 5);
      expect(await inspected.query('local_library_state'), [
        {'singleton': 1, 'revision': 1, 'roots_json': null},
      ]);
      expect(await inspected.query('local_identity_reservation'), isEmpty);
      expect(await inspected.rawQuery('PRAGMA foreign_key_check'), isEmpty);
      final catalog = await database.getCatalogSnapshot();
      expect(catalog.revision, greaterThan(0));
      expect(catalog.favoriteIds, {'local:saved'});
      expect(catalog.playlists.single.trackIds, ['115:saved', 'local:saved']);
    } finally {
      await inspected.close();
    }
  });
}

Future<void> _createVersionOne(Database db, int version) async {
  await db.execute('''
    CREATE TABLE music_track (
      id TEXT PRIMARY KEY, source_id TEXT NOT NULL, source_type TEXT NOT NULL,
      title TEXT NOT NULL, artist TEXT NOT NULL DEFAULT '', album TEXT NOT NULL DEFAULT '',
      album_artist TEXT NOT NULL DEFAULT '', genre TEXT NOT NULL DEFAULT '',
      year INTEGER NOT NULL DEFAULT 0, track_number INTEGER NOT NULL DEFAULT 0,
      disc_number INTEGER NOT NULL DEFAULT 0, duration_ms INTEGER NOT NULL DEFAULT 0,
      artwork_uri TEXT NOT NULL DEFAULT '', file_name TEXT NOT NULL DEFAULT '',
      extension TEXT NOT NULL DEFAULT '', file_size INTEGER NOT NULL DEFAULT 0,
      sha1 TEXT NOT NULL DEFAULT '', pick_code TEXT NOT NULL DEFAULT '',
      parent_id TEXT NOT NULL DEFAULT '', file_path TEXT NOT NULL DEFAULT '',
      modified_at INTEGER NOT NULL DEFAULT 0, bitrate INTEGER NOT NULL DEFAULT 0,
      sample_rate INTEGER NOT NULL DEFAULT 0, channels INTEGER NOT NULL DEFAULT 0,
      lyrics TEXT NOT NULL DEFAULT '', cover_path TEXT NOT NULL DEFAULT '',
      metadata_loaded INTEGER NOT NULL DEFAULT 0, updated_at INTEGER NOT NULL
    )
  ''');
  await db.execute('''
    CREATE TABLE favorite (
      track_id TEXT PRIMARY KEY REFERENCES music_track(id) ON DELETE CASCADE,
      created_at INTEGER NOT NULL
    )
  ''');
  await db.execute('''
    CREATE TABLE playlist (
      id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL,
      created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL
    )
  ''');
  await db.execute('''
    CREATE TABLE playlist_item (
      playlist_id INTEGER NOT NULL REFERENCES playlist(id) ON DELETE CASCADE,
      track_id TEXT NOT NULL REFERENCES music_track(id) ON DELETE CASCADE,
      position INTEGER NOT NULL, PRIMARY KEY (playlist_id, track_id)
    )
  ''');
  await db.execute('''
    CREATE TABLE play_history (
      track_id TEXT PRIMARY KEY REFERENCES music_track(id) ON DELETE CASCADE,
      last_position_ms INTEGER NOT NULL DEFAULT 0, play_count INTEGER NOT NULL DEFAULT 0,
      last_played_at INTEGER NOT NULL
    )
  ''');
}
