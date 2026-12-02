import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../features/library/domain/music_playlist.dart';
import '../../features/library/domain/music_track.dart';

/// SQLite storage for library tracks, favorites, playlists, and play history.
///
/// OAuth credentials are strictly stored in [TokenStore], never in SQLite.
class MusicDatabase {
  MusicDatabase._(this._db);

  final Database _db;
  static bool _ffiInitialized = false;

  static void _ensureFactory() {
    if (Platform.isWindows || Platform.isLinux) {
      if (!_ffiInitialized) {
        sqfliteFfiInit();
        databaseFactory = databaseFactoryFfi;
        _ffiInitialized = true;
      }
    }
  }

  static Future<MusicDatabase> open({String? customPath}) async {
    _ensureFactory();
    final String dbPath;
    if (customPath != null) {
      dbPath = customPath;
    } else {
      final supportDir = await getApplicationSupportDirectory();
      await supportDir.create(recursive: true);
      dbPath = p.join(supportDir.path, 'tuneberth_library.db');
    }

    final db = await databaseFactory.openDatabase(
      dbPath,
      options: OpenDatabaseOptions(
        version: 1,
        onConfigure: (db) async {
          await db.execute('PRAGMA foreign_keys = ON');
        },
        onCreate: _onCreate,
      ),
    );
    return MusicDatabase._(db);
  }

  static Future<MusicDatabase> openInMemory() async {
    _ensureFactory();
    final db = await databaseFactoryFfi.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        version: 1,
        onConfigure: (db) async {
          await db.execute('PRAGMA foreign_keys = ON');
        },
        onCreate: _onCreate,
      ),
    );
    return MusicDatabase._(db);
  }

  static Future<void> _onCreate(Database db, int version) async {
    await db.execute('''
      CREATE TABLE music_track (
        id TEXT PRIMARY KEY,
        source_id TEXT NOT NULL,
        source_type TEXT NOT NULL,
        title TEXT NOT NULL,
        artist TEXT NOT NULL DEFAULT '',
        album TEXT NOT NULL DEFAULT '',
        album_artist TEXT NOT NULL DEFAULT '',
        genre TEXT NOT NULL DEFAULT '',
        year INTEGER NOT NULL DEFAULT 0,
        track_number INTEGER NOT NULL DEFAULT 0,
        disc_number INTEGER NOT NULL DEFAULT 0,
        duration_ms INTEGER NOT NULL DEFAULT 0,
        artwork_uri TEXT NOT NULL DEFAULT '',
        file_name TEXT NOT NULL DEFAULT '',
        extension TEXT NOT NULL DEFAULT '',
        file_size INTEGER NOT NULL DEFAULT 0,
        sha1 TEXT NOT NULL DEFAULT '',
        pick_code TEXT NOT NULL DEFAULT '',
        parent_id TEXT NOT NULL DEFAULT '',
        file_path TEXT NOT NULL DEFAULT '',
        modified_at INTEGER NOT NULL DEFAULT 0,
        bitrate INTEGER NOT NULL DEFAULT 0,
        sample_rate INTEGER NOT NULL DEFAULT 0,
        channels INTEGER NOT NULL DEFAULT 0,
        lyrics TEXT NOT NULL DEFAULT '',
        cover_path TEXT NOT NULL DEFAULT '',
        metadata_loaded INTEGER NOT NULL DEFAULT 0,
        updated_at INTEGER NOT NULL
      )
    ''');
    await db.execute(
      'CREATE INDEX idx_music_track_source ON music_track(source_type)',
    );
    await db.execute(
      'CREATE INDEX idx_music_track_title ON music_track(title)',
    );
    await db.execute('''
      CREATE TABLE favorite (
        track_id TEXT PRIMARY KEY REFERENCES music_track(id) ON DELETE CASCADE,
        created_at INTEGER NOT NULL
      )
    ''');
    await db.execute('''
      CREATE TABLE playlist (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        name TEXT NOT NULL,
        created_at INTEGER NOT NULL,
        updated_at INTEGER NOT NULL
      )
    ''');
    await db.execute('''
      CREATE TABLE playlist_item (
        playlist_id INTEGER NOT NULL REFERENCES playlist(id) ON DELETE CASCADE,
        track_id TEXT NOT NULL REFERENCES music_track(id) ON DELETE CASCADE,
        position INTEGER NOT NULL,
        PRIMARY KEY (playlist_id, track_id)
      )
    ''');
    await db.execute('''
      CREATE TABLE play_history (
        track_id TEXT PRIMARY KEY REFERENCES music_track(id) ON DELETE CASCADE,
        last_position_ms INTEGER NOT NULL DEFAULT 0,
        play_count INTEGER NOT NULL DEFAULT 0,
        last_played_at INTEGER NOT NULL
      )
    ''');
  }

  static const _upsertTrackSql = '''
    INSERT INTO music_track (
      id, source_id, source_type, title, artist, album, album_artist, genre,
      year, track_number, disc_number, duration_ms, artwork_uri, file_name,
      extension, file_size, sha1, pick_code, parent_id, file_path, modified_at,
      bitrate, sample_rate, channels, lyrics, cover_path, metadata_loaded,
      updated_at
    ) VALUES (
      ?, ?, ?, ?, ?, ?, ?, ?,
      ?, ?, ?, ?, ?, ?,
      ?, ?, ?, ?, ?, ?, ?,
      ?, ?, ?, ?, ?, ?,
      ?
    )
    ON CONFLICT(id) DO UPDATE SET
      source_id = excluded.source_id,
      source_type = excluded.source_type,
      title = excluded.title,
      artist = excluded.artist,
      album = excluded.album,
      album_artist = excluded.album_artist,
      genre = excluded.genre,
      year = excluded.year,
      track_number = excluded.track_number,
      disc_number = excluded.disc_number,
      duration_ms = excluded.duration_ms,
      artwork_uri = excluded.artwork_uri,
      file_name = excluded.file_name,
      extension = excluded.extension,
      file_size = excluded.file_size,
      sha1 = excluded.sha1,
      pick_code = excluded.pick_code,
      parent_id = excluded.parent_id,
      file_path = excluded.file_path,
      modified_at = excluded.modified_at,
      bitrate = excluded.bitrate,
      sample_rate = excluded.sample_rate,
      channels = excluded.channels,
      lyrics = excluded.lyrics,
      cover_path = excluded.cover_path,
      metadata_loaded = excluded.metadata_loaded,
      updated_at = excluded.updated_at
  ''';

  Future<void> upsertTracks(List<MusicTrack> tracks) async {
    if (tracks.isEmpty) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    await _db.transaction((txn) async {
      final batch = txn.batch();
      for (final track in tracks) {
        batch.rawInsert(_upsertTrackSql, _trackToArgs(track, now));
      }
      await batch.commit(noResult: true);
    });
  }

  /// Replaces all tracks for [sourceType] while preserving favorites, playlists,
  /// and play history for tracks whose stable IDs still exist.
  Future<void> syncTracksForSource(
    MusicSourceType sourceType,
    List<MusicTrack> tracks,
  ) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final nextIds = {for (final track in tracks) track.id};
    await _db.transaction((txn) async {
      final existingRows = await txn.query(
        'music_track',
        columns: ['id'],
        where: 'source_type = ?',
        whereArgs: [sourceType.name],
      );
      final batch = txn.batch();
      for (final row in existingRows) {
        final id = row['id'] as String;
        if (!nextIds.contains(id)) {
          batch.delete('music_track', where: 'id = ?', whereArgs: [id]);
        }
      }
      for (final track in tracks) {
        batch.rawInsert(_upsertTrackSql, _trackToArgs(track, now));
      }
      await batch.commit(noResult: true);
    });
  }

  Future<void> deleteTracksBySource(MusicSourceType sourceType) async {
    await _db.delete(
      'music_track',
      where: 'source_type = ?',
      whereArgs: [sourceType.name],
    );
  }

  Future<List<MusicTrack>> getAllTracks() async {
    final rows = await _db.query('music_track');
    return [for (final row in rows) _trackFromRow(row)];
  }

  Future<List<MusicTrack>> getTracksBySource(MusicSourceType sourceType) async {
    final rows = await _db.query(
      'music_track',
      where: 'source_type = ?',
      whereArgs: [sourceType.name],
    );
    return [for (final row in rows) _trackFromRow(row)];
  }

  Future<MusicTrack?> getTrackById(String id) async {
    final rows = await _db.query(
      'music_track',
      where: 'id = ?',
      whereArgs: [id],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return _trackFromRow(rows.first);
  }

  Future<Set<String>> getFavoriteIds() async {
    final rows = await _db.query(
      'favorite',
      columns: ['track_id'],
      orderBy: 'created_at DESC',
    );
    return {for (final row in rows) row['track_id'] as String};
  }

  Future<void> setFavorite(String trackId, bool favorite) async {
    if (favorite) {
      await _db.insert('favorite', {
        'track_id': trackId,
        'created_at': DateTime.now().millisecondsSinceEpoch,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    } else {
      await _db.delete('favorite', where: 'track_id = ?', whereArgs: [trackId]);
    }
  }

  Future<List<MusicPlaylist>> getPlaylists() async {
    final playlistRows = await _db.query(
      'playlist',
      orderBy: 'updated_at DESC, id DESC',
    );
    final itemRows = await _db.query(
      'playlist_item',
      orderBy: 'playlist_id ASC, position ASC',
    );
    final trackMap = <int, List<String>>{};
    for (final row in itemRows) {
      final pid = row['playlist_id'] as int;
      final tid = row['track_id'] as String;
      trackMap.putIfAbsent(pid, () => []).add(tid);
    }

    return [
      for (final row in playlistRows)
        MusicPlaylist(
          id: row['id'] as int,
          name: row['name'] as String,
          trackIds: List<String>.unmodifiable(trackMap[row['id'] as int] ?? []),
          createdAt: DateTime.fromMillisecondsSinceEpoch(
            row['created_at'] as int,
          ),
          updatedAt: DateTime.fromMillisecondsSinceEpoch(
            row['updated_at'] as int,
          ),
        ),
    ];
  }

  Future<int> createPlaylist(String name) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    return _db.insert('playlist', {
      'name': name.trim(),
      'created_at': now,
      'updated_at': now,
    });
  }

  Future<void> renamePlaylist(int playlistId, String name) async {
    await _db.update(
      'playlist',
      {
        'name': name.trim(),
        'updated_at': DateTime.now().millisecondsSinceEpoch,
      },
      where: 'id = ?',
      whereArgs: [playlistId],
    );
  }

  Future<void> deletePlaylist(int playlistId) async {
    await _db.delete('playlist', where: 'id = ?', whereArgs: [playlistId]);
  }

  Future<void> addTrackToPlaylist(int playlistId, String trackId) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    await _db.transaction((txn) async {
      final maxRows = await txn.rawQuery(
        'SELECT COALESCE(MAX(position), -1) AS max_pos FROM playlist_item WHERE playlist_id = ?',
        [playlistId],
      );
      final nextPos = ((maxRows.first['max_pos'] as int?) ?? -1) + 1;
      await txn.insert('playlist_item', {
        'playlist_id': playlistId,
        'track_id': trackId,
        'position': nextPos,
      }, conflictAlgorithm: ConflictAlgorithm.ignore);
      await txn.update(
        'playlist',
        {'updated_at': now},
        where: 'id = ?',
        whereArgs: [playlistId],
      );
    });
  }

  Future<void> removeTrackFromPlaylist(int playlistId, String trackId) async {
    await _db.delete(
      'playlist_item',
      where: 'playlist_id = ? AND track_id = ?',
      whereArgs: [playlistId, trackId],
    );
    await _db.update(
      'playlist',
      {'updated_at': DateTime.now().millisecondsSinceEpoch},
      where: 'id = ?',
      whereArgs: [playlistId],
    );
  }

  Future<void> recordPlayback(
    String trackId, {
    int positionMs = 0,
    bool incrementPlayCount = false,
  }) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final existing = await _db.query(
      'play_history',
      where: 'track_id = ?',
      whereArgs: [trackId],
      limit: 1,
    );
    if (existing.isEmpty) {
      await _db.insert('play_history', {
        'track_id': trackId,
        'last_position_ms': positionMs,
        'play_count': incrementPlayCount ? 1 : 0,
        'last_played_at': now,
      });
    } else {
      final count =
          (existing.first['play_count'] as int? ?? 0) +
          (incrementPlayCount ? 1 : 0);
      await _db.update(
        'play_history',
        {
          'last_position_ms': positionMs,
          'play_count': count,
          'last_played_at': now,
        },
        where: 'track_id = ?',
        whereArgs: [trackId],
      );
    }
  }

  Future<int> getLastPositionMs(String trackId) async {
    final rows = await _db.query(
      'play_history',
      columns: ['last_position_ms'],
      where: 'track_id = ?',
      whereArgs: [trackId],
      limit: 1,
    );
    if (rows.isEmpty) return 0;
    return rows.first['last_position_ms'] as int? ?? 0;
  }

  Future<List<PlayHistoryEntry>> getRecentHistory({int limit = 50}) async {
    final rows = await _db.query(
      'play_history',
      orderBy: 'last_played_at DESC',
      limit: limit,
    );
    return [
      for (final row in rows)
        PlayHistoryEntry(
          trackId: row['track_id'] as String,
          lastPositionMs: row['last_position_ms'] as int? ?? 0,
          playCount: row['play_count'] as int? ?? 0,
          lastPlayedAt: DateTime.fromMillisecondsSinceEpoch(
            row['last_played_at'] as int? ?? 0,
          ),
        ),
    ];
  }

  Future<void> close() => _db.close();

  static List<Object?> _trackToArgs(MusicTrack track, int now) => [
    track.id,
    track.sourceId,
    track.sourceType.name,
    track.title,
    track.artist,
    track.album,
    track.albumArtist,
    track.genre,
    track.year,
    track.trackNumber,
    track.discNumber,
    track.duration?.inMilliseconds ?? 0,
    track.artwork?.toString() ?? '',
    track.fileName,
    track.extension,
    track.fileSize,
    track.sha1,
    track.pickCode,
    track.parentId,
    track.filePath,
    track.modifiedAt,
    track.bitrate,
    track.sampleRate,
    track.channels,
    track.lyrics,
    track.coverPath,
    track.metadataLoaded ? 1 : 0,
    now,
  ];

  static MusicTrack _trackFromRow(Map<String, Object?> row) {
    final sourceName = row['source_type'] as String? ?? 'local';
    final sourceType = sourceName == MusicSourceType.cloud115.name
        ? MusicSourceType.cloud115
        : MusicSourceType.local;
    final durationMs = row['duration_ms'] as int? ?? 0;
    final artworkRaw = row['artwork_uri'] as String? ?? '';
    return MusicTrack(
      id: row['id'] as String,
      sourceId: row['source_id'] as String? ?? '',
      sourceType: sourceType,
      title: row['title'] as String? ?? '',
      artist: row['artist'] as String? ?? '',
      album: row['album'] as String? ?? '',
      albumArtist: row['album_artist'] as String? ?? '',
      genre: row['genre'] as String? ?? '',
      year: row['year'] as int? ?? 0,
      trackNumber: row['track_number'] as int? ?? 0,
      discNumber: row['disc_number'] as int? ?? 0,
      duration: durationMs > 0 ? Duration(milliseconds: durationMs) : null,
      artwork: artworkRaw.isNotEmpty ? Uri.tryParse(artworkRaw) : null,
      fileName: row['file_name'] as String? ?? '',
      extension: row['extension'] as String? ?? '',
      fileSize: row['file_size'] as int? ?? 0,
      sha1: row['sha1'] as String? ?? '',
      pickCode: row['pick_code'] as String? ?? '',
      parentId: row['parent_id'] as String? ?? '',
      filePath: row['file_path'] as String? ?? '',
      modifiedAt: row['modified_at'] as int? ?? 0,
      bitrate: row['bitrate'] as int? ?? 0,
      sampleRate: row['sample_rate'] as int? ?? 0,
      channels: row['channels'] as int? ?? 0,
      lyrics: row['lyrics'] as String? ?? '',
      coverPath: row['cover_path'] as String? ?? '',
      metadataLoaded: (row['metadata_loaded'] as int? ?? 0) == 1,
    );
  }
}
