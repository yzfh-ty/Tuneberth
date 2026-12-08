import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../features/library/domain/music_playlist.dart';
import '../../features/library/domain/music_track.dart';
import '../../features/library/domain/track_metadata_override.dart';
import '../../features/library/domain/library_catalog_snapshot.dart';
import '../../features/library/domain/local_folder_relocation.dart';
import '../../features/library/data/local_path_identity.dart';
import '../backup/backup_restore_identity.dart';
import 'music_database_restore.dart';
import 'music_database_snapshot.dart';

part 'music_database_restore_store.dart';
part 'music_database_metadata.dart';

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

    return _open(databaseFactory, dbPath);
  }

  static Future<MusicDatabase> openInMemory() async {
    _ensureFactory();
    return _open(databaseFactoryFfi, inMemoryDatabasePath);
  }

  static Future<MusicDatabase> _open(
    DatabaseFactory factory,
    String path,
  ) async {
    final watch = Stopwatch()..start();
    while (true) {
      var migrationEntered = false;
      try {
        final db = await factory.openDatabase(
          path,
          options: OpenDatabaseOptions(
            version: 9,
            // Native sqflite shares database IDs across engines by default,
            // but does not reference-count their closes. Each owner closes
            // only its own connection after draining its operations.
            singleInstance: false,
            onConfigure: _configure,
            onCreate: (db, version) {
              migrationEntered = true;
              return _onCreate(db, version);
            },
            onUpgrade: (db, oldVersion, newVersion) {
              migrationEntered = true;
              return _onUpgrade(db, oldVersion, newVersion);
            },
          ),
        );
        return MusicDatabase._(db);
      } on DatabaseException catch (error) {
        // A simultaneous cold engine may hold the schema-upgrade BEGIN. The
        // factory closes failed opens. Retry only before a migration ran.
        if (migrationEntered ||
            !_isBusy(error) ||
            watch.elapsedMilliseconds >= 5000) {
          rethrow;
        }
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
    }
  }

  static Future<void> _configure(Database db) async {
    // sqflite's native/FFI worker can serve several independent connections on
    // one thread. A native busy wait would block the holder's next COMMIT too.
    // Yield in Dart before BEGIN instead; never replay an entered transaction.
    await db.execute('PRAGMA busy_timeout = 0');
    await db.execute('PRAGMA foreign_keys = ON');
    // File connections keep a stable reader snapshot while another owner
    // commits. SQLite returns "memory" for an in-memory database.
    final watch = Stopwatch()..start();
    while (true) {
      try {
        await db.rawQuery('PRAGMA journal_mode = WAL');
        break;
      } on DatabaseException catch (error) {
        // This configuration query is idempotent and precedes all mutations.
        if (!_isBusy(error) || watch.elapsedMilliseconds >= 5000) rethrow;
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
    }
  }

  static bool _isBusy(DatabaseException error) {
    final code = error.getResultCode();
    return code != null && (code & 0xff) == 5;
  }

  Future<T> _transaction<T>(
    Future<T> Function(Transaction txn) action, {
    bool? exclusive,
  }) async {
    final watch = Stopwatch()..start();
    while (true) {
      var entered = false;
      try {
        return await _db.transaction((txn) {
          entered = true;
          return action(txn);
        }, exclusive: exclusive);
      } on DatabaseException catch (error) {
        // No SQL from the caller has run if BEGIN failed. Once the callback
        // starts (including COMMIT/ACK failures), report the real error exactly
        // once. A retry after an uncertain mutation is the caller's decision.
        if (entered || !_isBusy(error) || watch.elapsedMilliseconds >= 5000) {
          rethrow;
        }
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
    }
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
        duration_micros INTEGER,
        artwork_uri TEXT NOT NULL DEFAULT '',
        file_name TEXT NOT NULL DEFAULT '',
        extension TEXT NOT NULL DEFAULT '',
        file_size INTEGER NOT NULL DEFAULT 0,
        sha1 TEXT NOT NULL DEFAULT '',
        pick_code TEXT NOT NULL DEFAULT '',
        parent_id TEXT NOT NULL DEFAULT '',
        file_path TEXT NOT NULL DEFAULT '',
        modified_at INTEGER NOT NULL DEFAULT 0,
        file_modified_micros INTEGER NOT NULL DEFAULT 0,
        bitrate INTEGER NOT NULL DEFAULT 0,
        sample_rate INTEGER NOT NULL DEFAULT 0,
        channels INTEGER NOT NULL DEFAULT 0,
        lyrics TEXT NOT NULL DEFAULT '',
        cover_path TEXT NOT NULL DEFAULT '',
        metadata_loaded INTEGER NOT NULL DEFAULT 0,
        local_identity_pinned INTEGER NOT NULL DEFAULT 0,
        restored_origin_json TEXT,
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
    await _createLocalIdentityState(db);
    await _createCatalogState(db);
    await _createBackupOrigin(db);
    await _createRestoredTrackReferenceState(db);
    await _createBackupRestoreState(db);
    await _createBackupRestoreMaintenanceState(db);
    await _createRestoredTrackReferenceCatalogTriggers(db);
    await _createMetadataOverrideState(db);
  }

  static Future<void> _createBackupOrigin(Database db) async {
    await db.execute('''
      CREATE TABLE backup_origin (
        singleton INTEGER PRIMARY KEY CHECK(singleton = 1),
        library_id TEXT NOT NULL CHECK(
          typeof(library_id) = 'text' AND length(library_id) = 32
          AND library_id NOT GLOB '*[^0-9a-f]*'
        )
      )
    ''');
    final random = Random.secure();
    final id = List.generate(
      16,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
    await db.insert('backup_origin', {'singleton': 1, 'library_id': id});
  }

  /// Stable library provenance for imported playlist mapping, never an account
  /// identity. A restore keeps the destination's own origin. Missing/corrupt
  /// state must fail rather than silently assigning an existing library a new
  /// identity and duplicating imports from later backups.
  Future<String> getBackupLibraryId() async {
    final rows = await _db.query('backup_origin');
    if (rows.length != 1 ||
        rows.single['singleton'] != 1 ||
        rows.single['library_id'] is! String ||
        !RegExp(r'^[0-9a-f]{32}$')
            .hasMatch(rows.single['library_id'] as String)) {
      throw StateError('曲库备份标识无效，请修复数据后重试');
    }
    return rows.single['library_id'] as String;
  }

  static Future<void> _createCatalogState(Database db) async {
    await db.execute('''
      CREATE TABLE library_catalog_state (
        singleton INTEGER PRIMARY KEY CHECK(singleton = 1),
        revision INTEGER NOT NULL DEFAULT 0
          CHECK(typeof(revision) = 'integer' AND revision >= 0)
      )
    ''');
    await db.insert('library_catalog_state', {'singleton': 1, 'revision': 0});
    // Row triggers cover bulk writes, foreign-key cascades, migrations and
    // separate connections. The revision commits or rolls back with the data.
    // It is a monotonic invalidation token, not an operation count; consumers
    // reload on an explicit owner event/ACK, never poll after each row change.
    for (final table in [
      'music_track',
      'favorite',
      'playlist',
      'playlist_item',
      'play_history',
    ]) {
      for (final action in ['INSERT', 'UPDATE', 'DELETE']) {
        await db.execute('''
          CREATE TRIGGER catalog_${table}_${action.toLowerCase()}
          AFTER $action ON $table
          BEGIN
            UPDATE library_catalog_state SET revision = revision + 1
              WHERE singleton = 1;
          END
        ''');
      }
    }
  }

  static Future<void> _createLocalIdentityState(Database db) async {
    await db.execute('''
      CREATE TABLE local_library_state (
        singleton INTEGER PRIMARY KEY CHECK(singleton = 1),
        revision INTEGER NOT NULL DEFAULT 0,
        roots_json TEXT
      )
    ''');
    await db.insert('local_library_state', {'singleton': 1, 'revision': 0});
    // Deliberately no foreign key: reservations survive catalog deletion.
    await db.execute('''
      CREATE TABLE local_identity_reservation (
        track_id TEXT PRIMARY KEY
      )
    ''');
  }

  static Future<void> _onUpgrade(
    Database db,
    int oldVersion,
    int newVersion,
  ) async {
    // New reference storage must exist before older restore migrations install
    // their table fences. Backfill later, after provenance columns exist and
    // before installing this new table's maintenance/catalog triggers.
    if (oldVersion < 8) await _createRestoredTrackReferenceState(db);
    if (oldVersion < 2) {
      await db.execute('''
        ALTER TABLE music_track
        ADD COLUMN file_modified_micros INTEGER NOT NULL DEFAULT 0
      ''');
    }
    if (oldVersion < 3) {
      await db.execute('''
        ALTER TABLE music_track
        ADD COLUMN local_identity_pinned INTEGER NOT NULL DEFAULT 0
      ''');
      await _createLocalIdentityState(db);
    }
    if (oldVersion < 4) {
      // Initial zero describes the complete migrated catalog. Existing rows
      // and their associations are preserved; no source is re-synchronized.
      await _createCatalogState(db);
    }
    if (oldVersion < 5) {
      await _createBackupOrigin(db);
    }
    if (oldVersion < 6) {
      await db.execute(
        'ALTER TABLE music_track ADD COLUMN restored_origin_json TEXT',
      );
      await db.execute(
        'ALTER TABLE music_track ADD COLUMN duration_micros INTEGER',
      );
      // Null preserves the legacy millisecond decoder without rewriting rows
      // or advancing the catalog revision during schema-only migration.
      await _createBackupRestoreState(db);
    }
    if (oldVersion < 8) await _backfillRestoredTrackReferences(db);
    if (oldVersion < 7) {
      await _createBackupRestoreMaintenanceState(db);
    }
    if (oldVersion < 8) {
      await _createRestoredTrackReferenceCatalogTriggers(db);
      await _installRestoredTrackReferenceFences(db);
    }
    if (oldVersion < 9) await _createMetadataOverrideState(db);
  }

  static const _upsertTrackSql = '''
    INSERT INTO music_track (
      id, source_id, source_type, title, artist, album, album_artist, genre,
      year, track_number, disc_number, duration_ms, duration_micros, artwork_uri, file_name,
      extension, file_size, sha1, pick_code, parent_id, file_path, modified_at, file_modified_micros,
      bitrate, sample_rate, channels, lyrics, cover_path, metadata_loaded,
      local_identity_pinned, restored_origin_json, updated_at
    ) VALUES (
      ?, ?, ?, ?, ?, ?, ?, ?,
      ?, ?, ?, ?, ?, ?, ?,
      ?, ?, ?, ?, ?, ?, ?, ?,
      ?, ?, ?, ?, ?, ?,
      ?, ?, ?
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
      duration_micros = excluded.duration_micros,
      artwork_uri = excluded.artwork_uri,
      file_name = excluded.file_name,
      extension = excluded.extension,
      file_size = excluded.file_size,
      sha1 = excluded.sha1,
      pick_code = excluded.pick_code,
      parent_id = excluded.parent_id,
      file_path = excluded.file_path,
      modified_at = excluded.modified_at,
      file_modified_micros = excluded.file_modified_micros,
      bitrate = excluded.bitrate,
      sample_rate = excluded.sample_rate,
      channels = excluded.channels,
      lyrics = excluded.lyrics,
      cover_path = excluded.cover_path,
      metadata_loaded = excluded.metadata_loaded,
      local_identity_pinned = excluded.local_identity_pinned,
      restored_origin_json = excluded.restored_origin_json,
      updated_at = excluded.updated_at
  ''';

  Future<void> upsertTracks(List<MusicTrack> tracks) async {
    if (tracks.isEmpty) return;
    _validateTrackOrigins(tracks);
    final now = DateTime.now().millisecondsSinceEpoch;
    await _transaction((txn) async {
      await _validatePinnedIdentities(txn, tracks);
      final batch = txn.batch();
      for (final track in tracks) {
        batch.rawInsert(_upsertTrackSql, _trackToArgs(track, now));
      }
      await batch.commit(noResult: true);
      await _mergeStoredTrackReferences(txn, [
        for (final track in tracks)
          if (track.restoredFrom != null)
            _referenceForOrigin(track.restoredFrom!),
      ]);
      await _reservePinnedIdentities(txn, tracks);
      if (tracks.any((track) => track.sourceType == MusicSourceType.local)) {
        await _advanceLocalRevision(txn);
      }
    });
  }

  /// Imports legacy preference roots once. Thereafter even an empty DB list
  /// wins over stale preference mirrors left by a failed write or crash.
  Future<List<String>> initializeLocalSources(List<String> fallbackRoots) =>
      _transaction((txn) async {
        final state = (await txn.query('local_library_state')).single;
        final initialized = _decodeLocalRoots(state['roots_json']);
        if (initialized != null) return initialized;
        final roots = _cleanLocalRoots(fallbackRoots);
        await txn.update('local_library_state', {
          'roots_json': jsonEncode(roots),
          'revision': (state['revision'] as int) + 1,
        }, where: 'singleton = 1');
        return roots;
      });

  Future<void> setLocalSources(List<String> selectedRoots) async {
    final roots = _cleanLocalRoots(selectedRoots);
    await _transaction((txn) async {
      final state = (await txn.query('local_library_state')).single;
      if (state['roots_json'] == jsonEncode(roots)) return;
      await txn.update('local_library_state', {
        'roots_json': jsonEncode(roots),
        'revision': (state['revision'] as int) + 1,
      }, where: 'singleton = 1');
    });
  }

  Future<LocalLibrarySnapshot> getLocalLibrarySnapshot() => _transaction((
    txn,
  ) async {
    final state = (await txn.query('local_library_state')).single;
    final rows = await txn.query(
      'music_track',
      where: 'source_type = ?',
      whereArgs: [MusicSourceType.local.name],
    );
    final reservations = await txn.query('local_identity_reservation');
    return LocalLibrarySnapshot(
      revision: state['revision'] as int,
      roots: _decodeLocalRoots(state['roots_json']),
      tracks: rows.map(_trackFromRow),
      reservedIdentityIds: reservations.map((row) => row['track_id'] as String),
    );
  });

  static List<String> _cleanLocalRoots(Iterable<String> selected) {
    final roots = <String>[];
    final seen = <String>{};
    for (final root in selected) {
      final value = root.trim();
      if (value.isEmpty) continue;
      final key = LocalPathIdentity.normalize(
        value.startsWith('content://') ? value : p.normalize(p.absolute(value)),
      );
      if (seen.add(key)) roots.add(value);
    }
    return List.unmodifiable(roots);
  }

  static List<String>? _decodeLocalRoots(Object? value) {
    if (value == null) return null;
    try {
      final decoded = jsonDecode(value as String);
      if (decoded is! List || decoded.any((root) => root is! String)) {
        throw const FormatException();
      }
      return List.unmodifiable(decoded.cast<String>());
    } catch (_) {
      throw StateError('本地音乐来源设置损坏，请恢复数据库后重试');
    }
  }

  static Future<void> _advanceLocalRevision(Transaction txn) => txn
      .rawUpdate(
        'UPDATE local_library_state SET revision = revision + 1 WHERE singleton = 1',
      )
      .then((_) {});

  static Future<void> _validatePinnedIdentities(
    Transaction txn,
    List<MusicTrack> tracks, {
    bool allowPathChanges = false,
  }) async {
    final reservations = {
      for (final row in await txn.query('local_identity_reservation'))
        row['track_id'] as String,
    };
    if (reservations.isEmpty) return;
    final existing = {
      for (final row in await txn.query(
        'music_track',
        columns: ['id', 'file_path', 'local_identity_pinned'],
      ))
        row['id'] as String: row,
    };
    for (final track in tracks) {
      if (!reservations.contains(track.id)) continue;
      final previous = existing[track.id];
      if (track.sourceType != MusicSourceType.local ||
          !track.localIdentityPinned ||
          previous == null ||
          previous['local_identity_pinned'] != 1 ||
          (!allowPathChanges &&
              !LocalPathIdentity.samePath(
                track.filePath,
                previous['file_path'] as String,
              ))) {
        throw StateError('本地音频身份已保留，请重新扫描后重试');
      }
    }
  }

  static Future<void> _reservePinnedIdentities(
    Transaction txn,
    Iterable<MusicTrack> tracks,
  ) async {
    final batch = txn.batch();
    for (final track in tracks) {
      if (!track.localIdentityPinned) continue;
      if (track.sourceType != MusicSourceType.local ||
          track.filePath.isEmpty ||
          track.filePath.startsWith('content://')) {
        throw StateError('只能固定普通本地文件的音乐身份');
      }
      batch.insert('local_identity_reservation', {
        'track_id': track.id,
      }, conflictAlgorithm: ConflictAlgorithm.ignore);
    }
    await batch.commit(noResult: true);
  }

  /// Enrichment can only update an existing, unchanged cloud file. It never
  /// reinserts a removed row or replaces file identity, favorites, or history.
  Future<bool> updateCloudMetadataIfUnchanged(
    MusicTrack expected,
    MusicTrack enriched, {
    bool Function()? isCancelled,
  }) async {
    if (!expected.isCloud ||
        !enriched.isCloud ||
        expected.id != enriched.id ||
        !enriched.metadataLoaded) {
      return false;
    }
    return _transaction((txn) async {
      if (isCancelled?.call() ?? false) return false;
      final changed = await txn.update(
        'music_track',
        {
          'title': enriched.title,
          'artist': enriched.artist,
          'album': enriched.album,
          'album_artist': enriched.albumArtist,
          'genre': enriched.genre,
          'year': enriched.year,
          'track_number': enriched.trackNumber,
          'disc_number': enriched.discNumber,
          'duration_ms': enriched.duration?.inMilliseconds ?? 0,
          'duration_micros': enriched.duration?.inMicroseconds,
          'artwork_uri': enriched.artwork?.toString() ?? '',
          'bitrate': enriched.bitrate,
          'sample_rate': enriched.sampleRate,
          'channels': enriched.channels,
          'lyrics': enriched.lyrics,
          'cover_path': enriched.coverPath,
          'metadata_loaded': 1,
          'updated_at': DateTime.now().millisecondsSinceEpoch,
        },
        where: '''
          id = ? AND source_type = ? AND source_id = ? AND sha1 = ?
          AND file_size = ? AND modified_at = ? AND file_name = ?
          AND extension = ?
        ''',
        whereArgs: [
          expected.id,
          MusicSourceType.cloud115.name,
          expected.sourceId,
          expected.sha1,
          expected.fileSize,
          expected.modifiedAt,
          expected.fileName,
          expected.extension,
        ],
      );
      return changed > 0;
    });
  }

  /// Replaces all tracks for [sourceType] while preserving favorites, playlists,
  /// and play history for tracks whose stable IDs still exist.
  Future<void> syncTracksForSource(
    MusicSourceType sourceType,
    List<MusicTrack> tracks, {
    Map<String, String> trackIdMigrations = const {},
    bool Function()? isCancelled,
    int? expectedLocalRevision,
    List<String>? localRoots,
    bool relocatePinnedIdentities = false,
  }) async {
    _validateTrackOrigins(tracks);
    if (tracks.any((track) => track.sourceType != sourceType)) {
      throw ArgumentError(
        'Every synchronized track must belong to the selected source.',
      );
    }
    final now = DateTime.now().millisecondsSinceEpoch;
    final nextIds = {for (final track in tracks) track.id};
    if (nextIds.length != tracks.length) {
      throw ArgumentError('Synchronized track IDs must be unique.');
    }
    if ((expectedLocalRevision != null || localRoots != null) &&
        sourceType != MusicSourceType.local) {
      throw ArgumentError('Local source state requires a local snapshot.');
    }
    if (relocatePinnedIdentities &&
        (sourceType != MusicSourceType.local ||
            expectedLocalRevision == null ||
            localRoots == null)) {
      throw ArgumentError(
        'Relocation requires an atomic local state revision and roots.',
      );
    }
    await _transaction((txn) async {
      if (isCancelled?.call() ?? false) return;
      if (expectedLocalRevision != null) {
        final state = (await txn.query('local_library_state')).single;
        if (state['revision'] != expectedLocalRevision) {
          throw const LocalFolderRelocationException(
            '本地音乐库已发生变化，请重新核对目录后重试',
            isStale: true,
          );
        }
      }
      final existingRows = await txn.query(
        'music_track',
        columns: ['id'],
        where: 'source_type = ?',
        whereArgs: [sourceType.name],
      );
      final existingIds = {for (final row in existingRows) row['id'] as String};
      final migrations = {
        for (final entry in trackIdMigrations.entries)
          if (entry.key != entry.value) entry.key: entry.value,
      };
      for (final migration in migrations.entries) {
        if (!existingIds.contains(migration.key) ||
            !nextIds.contains(migration.value)) {
          throw ArgumentError(
            'Track ID migrations must map existing source rows to replacement rows.',
          );
        }
      }
      await _validatePinnedIdentities(
        txn,
        tracks,
        allowPathChanges: relocatePinnedIdentities,
      );
      if (relocatePinnedIdentities) {
        final occupied = <String, String>{};
        for (final row in await txn.query(
          'music_track',
          columns: ['id', 'source_type', 'file_path'],
        )) {
          if (row['source_type'] == MusicSourceType.cloud115.name ||
              row['source_type'] == MusicSourceType.unresolved.name) {
            continue;
          }
          final path = row['file_path'] as String;
          if (path.isEmpty || path.startsWith('content://')) continue;
          occupied[LocalPathIdentity.normalize(p.normalize(p.absolute(path)))] =
              row['id'] as String;
        }
        final nextPaths = <String>{};
        for (final track in tracks) {
          if (track.filePath.isEmpty ||
              track.filePath.startsWith('content://')) {
            continue;
          }
          final path = LocalPathIdentity.normalize(
            p.normalize(p.absolute(track.filePath)),
          );
          if (!nextPaths.add(path) ||
              (occupied[path] != null && occupied[path] != track.id)) {
            throw const LocalFolderRelocationException('目标曲目已属于另一条曲库记录，请重新核对');
          }
        }
      }
      final pinnedRows = await txn.query(
        'music_track',
        columns: ['id'],
        where: 'local_identity_pinned = 1',
      );
      if (pinnedRows.any((row) => migrations.containsKey(row['id']))) {
        throw StateError('已固定的本地音乐身份不能被重新分配');
      }
      if (isCancelled?.call() ?? false) return;
      final batch = txn.batch();
      for (final track in tracks) {
        batch.rawInsert(_upsertTrackSql, _trackToArgs(track, now));
      }
      await batch.commit(noResult: true);
      if (migrations.isNotEmpty) {
        await _migrateTrackLinks(txn, migrations);
      }
      final deletions = txn.batch();
      for (final row in existingRows) {
        final id = row['id'] as String;
        if (!nextIds.contains(id)) {
          deletions.delete('music_track', where: 'id = ?', whereArgs: [id]);
        }
      }
      await deletions.commit(noResult: true);
      await _mergeStoredTrackReferences(txn, [
        for (final track in tracks)
          if (track.restoredFrom != null)
            _referenceForOrigin(track.restoredFrom!),
      ]);
      await _reservePinnedIdentities(txn, tracks);
      if (sourceType == MusicSourceType.local) {
        if (localRoots != null) {
          await txn.update('local_library_state', {
            'roots_json': jsonEncode(_cleanLocalRoots(localRoots)),
          }, where: 'singleton = 1');
        }
        await _advanceLocalRevision(txn);
      }
    });
  }

  /// Snapshot first: a legacy ID may also become a different file's new ID.
  /// Moving links sequentially would attach them to the wrong track in a chain.
  static Future<void> _migrateTrackLinks(
    Transaction txn,
    Map<String, String> migrations,
  ) async {
    await _migrateMetadataOverrides(txn, migrations);
    final favorites = await txn.query('favorite');
    final playlistItems = await txn.query('playlist_item');
    final history = await txn.query('play_history');
    final removals = txn.batch();
    for (final oldId in migrations.keys) {
      for (final table in ['favorite', 'playlist_item', 'play_history']) {
        removals.delete(table, where: 'track_id = ?', whereArgs: [oldId]);
      }
    }
    await removals.commit(noResult: true);

    final insertions = txn.batch();
    for (final row in favorites) {
      final replacement = migrations[row['track_id']];
      if (replacement == null) continue;
      insertions.insert('favorite', {
        ...row,
        'track_id': replacement,
      }, conflictAlgorithm: ConflictAlgorithm.ignore);
    }
    for (final row in playlistItems) {
      final replacement = migrations[row['track_id']];
      if (replacement == null) continue;
      insertions.insert('playlist_item', {
        ...row,
        'track_id': replacement,
      }, conflictAlgorithm: ConflictAlgorithm.ignore);
    }
    for (final row in history) {
      final replacement = migrations[row['track_id']];
      if (replacement == null) continue;
      insertions.rawInsert(
        '''
        INSERT INTO play_history (track_id, last_position_ms, play_count, last_played_at)
        VALUES (?, ?, ?, ?)
        ON CONFLICT(track_id) DO UPDATE SET
          last_position_ms = CASE
            WHEN excluded.last_played_at >= play_history.last_played_at
            THEN excluded.last_position_ms ELSE play_history.last_position_ms END,
          play_count = play_history.play_count + excluded.play_count,
          last_played_at = MAX(play_history.last_played_at, excluded.last_played_at)
      ''',
        [
          replacement,
          row['last_position_ms'],
          row['play_count'],
          row['last_played_at'],
        ],
      );
    }
    await insertions.commit(noResult: true);
  }

  Future<void> deleteTracksBySource(MusicSourceType sourceType) async {
    await _transaction((txn) async {
      await txn.delete(
        'music_track',
        where: 'source_type = ?',
        whereArgs: [sourceType.name],
      );
      if (sourceType == MusicSourceType.local) await _advanceLocalRevision(txn);
    });
  }

  Future<List<MusicTrack>> getAllTracks() async {
    final rows = await _db.query('music_track');
    return [for (final row in rows) _trackFromRow(row)];
  }

  Future<int> getCatalogRevision() => _readCatalogRevision(_db);

  static Future<int> _readCatalogRevision(DatabaseExecutor executor) async {
    final rows = await executor.query(
      'library_catalog_state',
      columns: ['revision'],
      where: 'singleton = 1',
    );
    if (rows.length != 1 || rows.single['revision'] is! int) {
      throw const LibraryCatalogUnavailableException();
    }
    final revision = rows.single['revision'] as int;
    if (revision < 0) throw const LibraryCatalogUnavailableException();
    return revision;
  }

  /// All reads use this transaction's executor. Independently reading rows,
  /// links and revision could combine states from different owner commits.
  Future<LibraryCatalogSnapshot> getCatalogSnapshot() async {
    final data = await _transaction((txn) async {
      final revision = await _readCatalogRevision(txn);
      final rows = await txn.query('music_track');
      final metadataOverrides = await txn.query('track_metadata_override');
      final favorites = await txn.query('favorite', columns: ['track_id']);
      final playlists = await _readPlaylistRows(txn);
      return (
        revision: revision,
        rows: rows,
        metadataOverrides: metadataOverrides,
        favorites: favorites,
        playlists: playlists,
      );
    }, exclusive: false);
    // Decode/copy after releasing the SQLite transaction so large libraries
    // do not hold the writer lock while constructing their UI model.
    return LibraryCatalogSnapshot(
      revision: data.revision,
      tracks: [for (final row in data.rows) _trackFromRow(row)],
      metadataOverrides: _activeMetadataOverrides(data.metadataOverrides, [
        for (final row in data.rows) _trackFromRow(row),
      ]),
      favoriteIds: [
        for (final row in data.favorites) row['track_id'] as String,
      ],
      playlists: _decodePlaylists(data.playlists.rows, data.playlists.items),
    );
  }

  /// Reads all SQLite user data through one transaction executor. Live DB/WAL
  /// files are never copied, and recent-history or UI projection limits do not
  /// truncate the export. Revisions describe this exact committed row set.
  Future<MusicDatabaseBackupSnapshot> getBackupSnapshot({
    bool requireNoRestoreMaintenance = false,
  }) async {
    final data = await _transaction((txn) async {
      if (requireNoRestoreMaintenance &&
          (await _readRestoreMaintenance(txn)).blocked) {
        throw const BackupRestoreException('恢复维护尚未完成，请稍后再导出备份');
      }
      final catalogRevision = await _readCatalogRevision(txn);
      final localStates = await txn.query('local_library_state');
      if (localStates.length != 1 ||
          _backupInteger(localStates.single, 'singleton') != 1) {
        throw _invalidBackupData();
      }
      final localState = localStates.single;
      final tracks = await txn.query('music_track', orderBy: 'id ASC');
      final metadataOverrides = await txn.query(
        'track_metadata_override',
        orderBy: 'track_id ASC',
      );
      final trackReferences = await _readTrackReferences(
        txn,
        tracks: tracks.map(_backupTrackFromRow),
      );
      final favorites = await txn.query('favorite', orderBy: 'track_id ASC');
      final playlists = await txn.rawQuery('''
        SELECT p.*, o.origin_library_id, o.origin_playlist_id FROM playlist p
        LEFT JOIN backup_playlist_origin o ON o.playlist_id = p.id
        ORDER BY p.id ASC
      ''');
      final playlistItems = await txn.query(
        'playlist_item',
        orderBy: 'playlist_id ASC, position ASC, track_id ASC',
      );
      final history = await txn.query('play_history', orderBy: 'track_id ASC');
      final reservations = await txn.query(
        'local_identity_reservation',
        orderBy: 'track_id ASC',
      );
      final restoredReservations = await txn.query(
        'restored_identity_reservation',
        orderBy: 'origin_library_id ASC, origin_track_id ASC',
      );
      final playlistTombstones = await txn.query(
        'backup_playlist_origin',
        where: 'playlist_id IS NULL',
        orderBy: 'origin_library_id ASC, origin_playlist_id ASC',
      );
      return (
        catalogRevision: catalogRevision,
        localState: localState,
        tracks: tracks,
        metadataOverrides: metadataOverrides,
        trackReferences: trackReferences,
        favorites: favorites,
        playlists: playlists,
        playlistItems: playlistItems,
        history: history,
        reservations: reservations,
        restoredReservations: restoredReservations,
        playlistTombstones: playlistTombstones,
      );
    }, exclusive: false);
    // Build/copy immutable values after releasing the SQLite transaction.
    final activeOverrides = _activeMetadataOverrides(data.metadataOverrides, [
      for (final row in data.tracks) _backupTrackFromRow(row),
    ], includeResets: true);
    return MusicDatabaseBackupSnapshot(
      catalogRevision: data.catalogRevision,
      localRevision: _backupNonnegativeInteger(data.localState, 'revision'),
      tracks: [
        for (final row in data.tracks)
          BackupTrackRecord(
            track: _backupTrackFromRow(row),
            updatedAtMillis: _backupInteger(row, 'updated_at'),
          ),
      ],
      metadataOverrides: [
        for (final row in data.metadataOverrides)
          if (activeOverrides.containsKey(row['track_id']))
            BackupMetadataOverrideRecord(
              trackId: row['track_id'] as String,
              value: _metadataOverrideFromRow(row),
              updatedAtMillis: row['updated_at'] as int,
            ),
      ],
      favorites: [
        for (final row in data.favorites)
          BackupFavoriteRecord(
            trackId: _backupText(row, 'track_id'),
            createdAtMillis: _backupInteger(row, 'created_at'),
          ),
      ],
      playlists: [
        for (final row in data.playlists)
          BackupPlaylistRecord(
            id: _backupInteger(row, 'id'),
            name: _backupText(row, 'name'),
            createdAtMillis: _backupInteger(row, 'created_at'),
            updatedAtMillis: _backupInteger(row, 'updated_at'),
            originLibraryId: row['origin_library_id'] as String?,
            originPlaylistId: row['origin_playlist_id'] as int?,
          ),
      ],
      playlistItems: [
        for (final row in data.playlistItems)
          BackupPlaylistItemRecord(
            playlistId: _backupInteger(row, 'playlist_id'),
            trackId: _backupText(row, 'track_id'),
            position: _backupInteger(row, 'position'),
          ),
      ],
      history: [
        for (final row in data.history)
          BackupHistoryRecord(
            trackId: _backupText(row, 'track_id'),
            lastPositionMs: _backupInteger(row, 'last_position_ms'),
            playCount: _backupInteger(row, 'play_count'),
            lastPlayedAtMillis: _backupInteger(row, 'last_played_at'),
          ),
      ],
      localRoots: _backupRoots(data.localState['roots_json']),
      reservedIdentityIds: [
        for (final row in data.reservations) _backupText(row, 'track_id'),
      ],
      restoredIdentityReservations: [
        for (final row in data.restoredReservations)
          RestoredTrackOrigin.decode(_backupText(row, 'origin_json')),
      ],
      restoredPlaylistTombstones: [
        for (final row in data.playlistTombstones)
          BackupPlaylistOriginTombstone(
            libraryId: _backupText(row, 'origin_library_id'),
            playlistId: _backupInteger(row, 'origin_playlist_id'),
          ),
      ],
      trackReferences: data.trackReferences,
    );
  }

  static FormatException _invalidBackupData() =>
      const FormatException('曲库备份数据无效，请修复数据后重试');

  static String _backupText(Map<String, Object?> row, String column) {
    final value = row[column];
    if (value is! String) throw _invalidBackupData();
    return value;
  }

  static int _backupInteger(Map<String, Object?> row, String column) {
    final value = row[column];
    if (value is! int) throw _invalidBackupData();
    return value;
  }

  static int _backupNonnegativeInteger(
    Map<String, Object?> row,
    String column,
  ) {
    final value = _backupInteger(row, column);
    if (value < 0) throw _invalidBackupData();
    return value;
  }

  static List<String>? _backupRoots(Object? value) {
    if (value == null) return null;
    if (value is! String) throw _invalidBackupData();
    try {
      final decoded = jsonDecode(value);
      if (decoded is! List || decoded.any((root) => root is! String)) {
        throw _invalidBackupData();
      }
      return decoded.cast<String>();
    } on FormatException {
      throw _invalidBackupData();
    }
  }

  static MusicTrack _backupTrackFromRow(Map<String, Object?> row) {
    // Playback's tolerant decoder intentionally accepts some legacy/corrupt
    // values. Backup must fail explicitly rather than export their meaning as
    // a different source, duration, flag or normalized artwork URI.
    for (final column in const [
      'id',
      'source_id',
      'source_type',
      'title',
      'artist',
      'album',
      'album_artist',
      'genre',
      'artwork_uri',
      'file_name',
      'extension',
      'sha1',
      'pick_code',
      'parent_id',
      'file_path',
      'lyrics',
      'cover_path',
    ]) {
      _backupText(row, column);
    }
    for (final column in const [
      'year',
      'track_number',
      'disc_number',
      'duration_ms',
      'file_size',
      'modified_at',
      'file_modified_micros',
      'bitrate',
      'sample_rate',
      'channels',
      'metadata_loaded',
      'local_identity_pinned',
      'updated_at',
    ]) {
      _backupInteger(row, column);
    }
    final source = _backupText(row, 'source_type');
    if (!MusicSourceType.values.any((value) => value.name == source)) {
      throw _invalidBackupData();
    }
    final durationMs = _backupNonnegativeInteger(row, 'duration_ms');
    if (Duration(milliseconds: durationMs).inMilliseconds != durationMs) {
      throw _invalidBackupData();
    }
    final durationMicros = row['duration_micros'];
    if (durationMicros != null &&
        (durationMicros is! int ||
            durationMicros < 0 ||
            Duration(microseconds: durationMicros).inMicroseconds !=
                durationMicros ||
            Duration(microseconds: durationMicros).inMilliseconds !=
                durationMs)) {
      throw _invalidBackupData();
    }
    for (final column in const ['metadata_loaded', 'local_identity_pinned']) {
      final flag = _backupInteger(row, column);
      if (flag != 0 && flag != 1) throw _invalidBackupData();
    }
    final rawArtwork = _backupText(row, 'artwork_uri');
    if (rawArtwork.isNotEmpty) {
      final artwork = Uri.tryParse(rawArtwork);
      if (artwork == null || artwork.toString() != rawArtwork) {
        throw _invalidBackupData();
      }
    }
    final originValue = row['restored_origin_json'];
    if (originValue != null && originValue is! String) {
      throw _invalidBackupData();
    }
    RestoredTrackOrigin? origin;
    if (originValue != null) {
      origin = RestoredTrackOrigin.decode(originValue as String);
    }
    if ((source == MusicSourceType.unresolved.name) != (origin != null) ||
        (origin != null && row['local_identity_pinned'] != 0)) {
      throw _invalidBackupData();
    }
    return _trackFromRow(row);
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
    await setFavorites([trackId], favorite);
  }

  /// One transaction makes a bulk edit all-or-nothing, including FK failures.
  Future<void> setFavorites(Iterable<String> trackIds, bool favorite) async {
    final ids = trackIds.toSet();
    if (ids.isEmpty) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    await _transaction((txn) async {
      final batch = txn.batch();
      for (final id in ids) {
        if (favorite) {
          batch.insert('favorite', {
            'track_id': id,
            'created_at': now,
          }, conflictAlgorithm: ConflictAlgorithm.ignore);
        } else {
          batch.delete('favorite', where: 'track_id = ?', whereArgs: [id]);
        }
      }
      await batch.commit(noResult: true);
    });
  }

  Future<List<MusicPlaylist>> getPlaylists() async {
    final data = await _transaction(_readPlaylistRows, exclusive: false);
    return _decodePlaylists(data.rows, data.items);
  }

  static Future<
    ({List<Map<String, Object?>> rows, List<Map<String, Object?>> items})
  >
  _readPlaylistRows(DatabaseExecutor executor) async {
    final playlistRows = await executor.query(
      'playlist',
      orderBy: 'updated_at DESC, id DESC',
    );
    final itemRows = await executor.query(
      'playlist_item',
      orderBy: 'playlist_id ASC, position ASC',
    );
    return (rows: playlistRows, items: itemRows);
  }

  static List<MusicPlaylist> _decodePlaylists(
    List<Map<String, Object?>> playlistRows,
    List<Map<String, Object?>> itemRows,
  ) {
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
    return _transaction(
      (txn) => txn.insert('playlist', {
        'name': name.trim(),
        'created_at': now,
        'updated_at': now,
      }),
    );
  }

  Future<void> renamePlaylist(int playlistId, String name) async {
    await _transaction(
      (txn) => txn.update(
        'playlist',
        {
          'name': name.trim(),
          'updated_at': DateTime.now().millisecondsSinceEpoch,
        },
        where: 'id = ?',
        whereArgs: [playlistId],
      ),
    );
  }

  Future<int> createPlaylistWithTracks(
    String name,
    List<String> trackIds,
  ) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    return _transaction((txn) async {
      final id = await txn.insert('playlist', {
        'name': name.trim(),
        'created_at': now,
        'updated_at': now,
      });
      final batch = txn.batch();
      var position = 0;
      for (final trackId in trackIds.toSet()) {
        batch.insert('playlist_item', {
          'playlist_id': id,
          'track_id': trackId,
          'position': position++,
        });
      }
      await batch.commit(noResult: true);
      return id;
    });
  }

  Future<void> setPlaylistTrackOrder(
    int playlistId,
    List<String> trackIds,
  ) async {
    await _transaction((txn) async {
      final playlists = await txn.query(
        'playlist',
        columns: ['id'],
        where: 'id = ?',
        whereArgs: [playlistId],
      );
      if (playlists.isEmpty) throw StateError('歌单不存在');
      final rows = await txn.query(
        'playlist_item',
        columns: ['track_id'],
        where: 'playlist_id = ?',
        whereArgs: [playlistId],
      );
      final currentIds = {for (final row in rows) row['track_id'] as String};
      if (trackIds.length != currentIds.length ||
          trackIds.toSet().length != currentIds.length ||
          !currentIds.containsAll(trackIds)) {
        throw ArgumentError('歌单内容已变更，请刷新后重新排序');
      }
      final batch = txn.batch();
      for (var position = 0; position < trackIds.length; position++) {
        batch.update(
          'playlist_item',
          {'position': position},
          where: 'playlist_id = ? AND track_id = ?',
          whereArgs: [playlistId, trackIds[position]],
        );
      }
      batch.update(
        'playlist',
        {'updated_at': DateTime.now().millisecondsSinceEpoch},
        where: 'id = ?',
        whereArgs: [playlistId],
      );
      await batch.commit(noResult: true);
    });
  }

  Future<void> deletePlaylist(int playlistId) async {
    await _transaction(
      (txn) => txn.delete('playlist', where: 'id = ?', whereArgs: [playlistId]),
    );
  }

  Future<void> addTrackToPlaylist(int playlistId, String trackId) async {
    await addTracksToPlaylist(playlistId, [trackId]);
  }

  /// Appends new identities in caller order and preserves existing positions.
  Future<void> addTracksToPlaylist(
    int playlistId,
    Iterable<String> trackIds,
  ) async {
    final ids = trackIds.toSet();
    if (ids.isEmpty) return;
    final now = DateTime.now().millisecondsSinceEpoch;
    await _transaction((txn) async {
      final playlists = await txn.query(
        'playlist',
        columns: ['id'],
        where: 'id = ?',
        whereArgs: [playlistId],
      );
      if (playlists.isEmpty) throw StateError('歌单不存在');
      final rows = await txn.query(
        'playlist_item',
        columns: ['track_id'],
        where: 'playlist_id = ?',
        whereArgs: [playlistId],
      );
      final existing = {for (final row in rows) row['track_id'] as String};
      final maxRows = await txn.rawQuery(
        'SELECT COALESCE(MAX(position), -1) AS max_pos FROM playlist_item WHERE playlist_id = ?',
        [playlistId],
      );
      var nextPos = ((maxRows.first['max_pos'] as int?) ?? -1) + 1;
      final batch = txn.batch();
      for (final id in ids) {
        if (existing.contains(id)) continue;
        batch.insert('playlist_item', {
          'playlist_id': playlistId,
          'track_id': id,
          'position': nextPos++,
        });
      }
      batch.update(
        'playlist',
        {'updated_at': now},
        where: 'id = ?',
        whereArgs: [playlistId],
      );
      await batch.commit(noResult: true);
    });
  }

  Future<void> removeTrackFromPlaylist(int playlistId, String trackId) async {
    await removeTracksFromPlaylist(playlistId, [trackId]);
  }

  Future<void> removeTracksFromPlaylist(
    int playlistId,
    Iterable<String> trackIds,
  ) async {
    final ids = trackIds.toSet();
    if (ids.isEmpty) return;
    await _transaction((txn) async {
      final batch = txn.batch();
      for (final id in ids) {
        batch.delete(
          'playlist_item',
          where: 'playlist_id = ? AND track_id = ?',
          whereArgs: [playlistId, id],
        );
      }
      batch.update(
        'playlist',
        {'updated_at': DateTime.now().millisecondsSinceEpoch},
        where: 'id = ?',
        whereArgs: [playlistId],
      );
      await batch.commit(noResult: true);
    });
  }

  Future<void> recordPlayback(
    String trackId, {
    int positionMs = 0,
    bool incrementPlayCount = false,
  }) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    await _transaction(
      (txn) => txn.rawInsert(
        '''
      INSERT INTO play_history (track_id, last_position_ms, play_count, last_played_at)
      VALUES (?, ?, ?, ?)
      ON CONFLICT(track_id) DO UPDATE SET
        last_position_ms = excluded.last_position_ms,
        play_count = play_history.play_count + excluded.play_count,
        last_played_at = excluded.last_played_at
    ''',
        [trackId, positionMs, incrementPlayCount ? 1 : 0, now],
      ),
    );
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

  Future<void> removeHistory(String trackId) async {
    await _transaction(
      (txn) => txn.delete(
        'play_history',
        where: 'track_id = ?',
        whereArgs: [trackId],
      ),
    );
  }

  /// Clears every history row, independently of the recent-history page limit.
  Future<void> clearHistory() async {
    await _transaction((txn) => txn.delete('play_history'));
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
    track.duration?.inMicroseconds,
    track.artwork?.toString() ?? '',
    track.fileName,
    track.extension,
    track.fileSize,
    track.sha1,
    track.pickCode,
    track.parentId,
    track.filePath,
    track.modifiedAt,
    track.fileModifiedMicros,
    track.bitrate,
    track.sampleRate,
    track.channels,
    track.lyrics,
    track.coverPath,
    track.metadataLoaded ? 1 : 0,
    track.localIdentityPinned ? 1 : 0,
    track.restoredFrom?.encode(),
    now,
  ];

  static MusicTrack _trackFromRow(Map<String, Object?> row) {
    final sourceName = row['source_type'] as String? ?? 'local';
    final sourceType = MusicSourceType.values.firstWhere(
      (source) => source.name == sourceName,
      orElse: () => MusicSourceType.local,
    );
    final durationMs = row['duration_ms'] as int? ?? 0;
    final artworkRaw = row['artwork_uri'] as String? ?? '';
    final durationMicros = row['duration_micros'];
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
      duration: durationMicros is int && durationMicros >= 0
          ? Duration(microseconds: durationMicros)
          : durationMs > 0
          ? Duration(milliseconds: durationMs)
          : null,
      artwork: artworkRaw.isNotEmpty ? Uri.tryParse(artworkRaw) : null,
      fileName: row['file_name'] as String? ?? '',
      extension: row['extension'] as String? ?? '',
      fileSize: row['file_size'] as int? ?? 0,
      sha1: row['sha1'] as String? ?? '',
      pickCode: row['pick_code'] as String? ?? '',
      parentId: row['parent_id'] as String? ?? '',
      filePath: row['file_path'] as String? ?? '',
      modifiedAt: row['modified_at'] as int? ?? 0,
      fileModifiedMicros: row['file_modified_micros'] as int? ?? 0,
      bitrate: row['bitrate'] as int? ?? 0,
      sampleRate: row['sample_rate'] as int? ?? 0,
      channels: row['channels'] as int? ?? 0,
      lyrics: row['lyrics'] as String? ?? '',
      coverPath: row['cover_path'] as String? ?? '',
      metadataLoaded: (row['metadata_loaded'] as int? ?? 0) == 1,
      localIdentityPinned: (row['local_identity_pinned'] as int? ?? 0) == 1,
      restoredFrom: RestoredTrackOrigin.tryDecode(
        row['restored_origin_json'] as String?,
      ),
    );
  }
}
