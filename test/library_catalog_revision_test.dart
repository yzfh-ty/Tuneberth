import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:tuneberth/core/network/cloud115_gateway.dart';
import 'package:tuneberth/core/storage/music_database.dart';
import 'package:tuneberth/features/library/data/local_library_scanner.dart';
import 'package:tuneberth/features/library/data/local_metadata_reader.dart';
import 'package:tuneberth/features/library/data/tuneberth_library_repository.dart';
import 'package:tuneberth/features/library/domain/library_catalog_snapshot.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';

const _catalogTables = [
  'music_track',
  'favorite',
  'playlist',
  'playlist_item',
  'play_history',
];

MusicTrack _track(
  String name, {
  MusicSourceType type = MusicSourceType.offline,
}) => MusicTrack(
  id: '${type == MusicSourceType.cloud115 ? '115' : type.name}:$name',
  sourceId: name,
  sourceType: type,
  title: name,
  extension: 'flac',
  filePath: type == MusicSourceType.cloud115 ? '' : '/catalog/$name.flac',
  fileSize: 4096,
  sha1: name.padRight(40, 'a').substring(0, 40),
  modifiedAt: 123,
);

Map<String, Object?> _snapshotValue(LibraryCatalogSnapshot snapshot) => {
  'revision': snapshot.revision,
  'tracks': {
    for (final track in snapshot.tracks)
      track.id: [
        track.title,
        track.sourceType.name,
        track.filePath,
        track.sha1,
      ],
  },
  'favoriteIds': snapshot.favoriteIds,
  'playlists': {
    for (final playlist in snapshot.playlists)
      playlist.id: [
        playlist.name,
        playlist.trackIds,
        playlist.createdAt.millisecondsSinceEpoch,
        playlist.updatedAt.millisecondsSinceEpoch,
      ],
  },
};

void _expectLinked(LibraryCatalogSnapshot snapshot) {
  final ids = snapshot.tracks.map((track) => track.id).toSet();
  expect(ids.containsAll(snapshot.favoriteIds), isTrue);
  for (final playlist in snapshot.playlists) {
    expect(ids.containsAll(playlist.trackIds), isTrue);
  }
}

Future<void> _removeRestoreSchema(DatabaseExecutor db) async {
  final fences = await db.rawQuery(
    "SELECT name FROM sqlite_master WHERE type = 'trigger' AND name LIKE 'restore_fence_%'",
  );
  expect(fences, hasLength(33));
  for (final fence in fences) {
    final name = (fence['name'] as String).replaceAll('"', '""');
    await db.execute('DROP TRIGGER "$name"');
  }
  for (final table in [
    'track_metadata_override',
    'backup_restore_pending',
    'backup_restore_receipt',
    'backup_playlist_origin',
    'restored_identity_reservation',
    'restored_track_reference',
    'backup_restore_maintenance',
    'backup_restore_maintenance_state',
    'backup_restore_maintenance_nonce',
  ]) {
    await db.execute('DROP TABLE $table');
  }
  await db.execute('ALTER TABLE music_track DROP COLUMN restored_origin_json');
  await db.execute('ALTER TABLE music_track DROP COLUMN duration_micros');
}

Map<String, Object?> _withoutRestoreColumns(Map<String, Object?> rows) => {
  ...rows,
  'music_track': [
    for (final row in rows['music_track']! as List<Map<String, Object?>>)
      {
        for (final entry in row.entries)
          if (entry.key != 'restored_origin_json' &&
              entry.key != 'duration_micros')
            entry.key: entry.value,
      },
  ],
};

/// Only synchronous registration is used by a catalog reload. Any accidental
/// cloud request fails here; this suite exercises real SQLite, not 115.
final class _CatalogGateway implements Cloud115Gateway {
  final registered = <String>[];
  @override
  void registerKnownTrack(MusicTrack track) => registered.add(track.id);
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Unexpected cloud operation: ${invocation.memberName}');
}

/// A provider callback can report SQLite BUSY after transaction admission.
/// Its primary result code must not make the database replay that callback.
final class _EnteredProviderBusy extends DatabaseException {
  _EnteredProviderBusy() : super('Provider failed after transaction entry');

  @override
  int getResultCode() => 5;
  @override
  Object? get result => null;
}

void main() {
  late Directory directory;
  late String databasePath;
  late MusicDatabase first;
  late MusicDatabase second;
  late List<MusicDatabase> connections;
  late List<Database> rawConnections;

  Future<MusicDatabase> openConnection() async {
    final db = await MusicDatabase.open(customPath: databasePath);
    connections.add(db);
    return db;
  }

  Future<void> closeConnection(MusicDatabase db) async {
    await db.close();
    connections.remove(db);
  }

  Future<Database> rawConnection() async {
    final db = await databaseFactoryFfi.openDatabase(
      databasePath,
      options: OpenDatabaseOptions(
        singleInstance: false,
        onConfigure: (db) async {
          await db.execute('PRAGMA foreign_keys = ON');
          await db.execute('PRAGMA busy_timeout = 0');
        },
      ),
    );
    rawConnections.add(db);
    return db;
  }

  Future<Map<String, Object?>> allRows(Database db) async => {
    for (final table in [
      ..._catalogTables,
      'local_library_state',
      'local_identity_reservation',
    ])
      table: await db.query(
        table,
        orderBy: table == 'playlist_item'
            ? 'playlist_id, position, track_id'
            : table == 'playlist'
            ? 'id'
            : table == 'local_library_state'
            ? 'singleton'
            : table == 'music_track'
            ? 'id'
            : 'track_id',
      ),
  };

  TuneberthLibraryRepository repository(
    MusicDatabase db,
    _CatalogGateway gateway,
  ) => TuneberthLibraryRepository(
    database: db,
    cloudGateway: gateway,
    localScanner: LocalLibraryScanner(metadataReader: LocalMetadataReader()),
  );

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('tuneberth-catalog-');
    databasePath = p.join(directory.path, 'library.db');
    connections = [];
    rawConnections = [];
    first = await openConnection();
    second = await openConnection();
  });

  tearDown(() async {
    for (final db in rawConnections.reversed) {
      await db.close();
    }
    for (final db in connections.reversed) {
      await db.close();
    }
    await directory.delete(recursive: true);
  });

  for (final versionThree in [false, true]) {
    test(
      'simultaneous independent opens establish schema eight on ${versionThree ? 'a version three' : 'an empty'} file',
      () async {
        final savedTrack = _track('parallel-migration');
        Map<String, Object?>? preservedRows;
        if (versionThree) {
          await first.upsertTracks([savedTrack]);
          await first.setFavorite(savedTrack.id, true);
          await first.createPlaylistWithTracks('Parallel open', [
            savedTrack.id,
          ]);
          await first.recordPlayback(
            savedTrack.id,
            positionMs: 1234,
            incrementPlayCount: true,
          );
        }
        await closeConnection(first);
        await closeConnection(second);
        if (versionThree) {
          final old = await rawConnection();
          preservedRows = await allRows(old);
          final triggers = await old.rawQuery(
            "SELECT name FROM sqlite_master WHERE type = 'trigger' AND sql LIKE '%library_catalog_state%'",
          );
          await old.transaction((txn) async {
            await _removeRestoreSchema(txn);
            for (final trigger in triggers) {
              final name = (trigger['name'] as String).replaceAll('"', '""');
              await txn.execute('DROP TRIGGER IF EXISTS "$name"');
            }
            await txn.execute('DROP TABLE library_catalog_state');
            await txn.execute('DROP TABLE backup_origin');
            await txn.execute('PRAGMA user_version = 3');
          });
          await old.close();
          rawConnections.remove(old);
        } else {
          databasePath = p.join(directory.path, 'simultaneously-created.db');
          expect(await File(databasePath).exists(), isFalse);
        }
        final opened = await Future.wait([openConnection(), openConnection()]);
        first = opened[0];
        second = opened[1];
        final raw = await rawConnection();
        expect(await raw.getVersion(), 9);
        final origin = await first.getBackupLibraryId();
        expect(origin, matches(RegExp(r'^[0-9a-f]{32}$')));
        expect(await second.getBackupLibraryId(), origin);
        expect(await raw.query('backup_origin'), [
          {'singleton': 1, 'library_id': origin},
        ]);
        expect(await raw.query('library_catalog_state'), hasLength(1));
        expect(
          (await raw.query('library_catalog_state')).single['singleton'],
          1,
        );
        expect(
          await first.getCatalogRevision(),
          await second.getCatalogRevision(),
        );
        expect(await raw.rawQuery('PRAGMA foreign_key_check'), isEmpty);
        if (versionThree) {
          expect(await allRows(raw), preservedRows);
          expect((await second.getCatalogSnapshot()).favoriteIds, {
            savedTrack.id,
          });
          expect(await second.getLastPositionMs(savedTrack.id), 1234);
        } else {
          expect((await first.getCatalogSnapshot()).tracks, isEmpty);
        }
        final before = await second.getCatalogRevision();
        await first.upsertTracks([_track('after-parallel-open')]);
        expect(await second.getCatalogRevision(), greaterThan(before));
      },
    );
  }

  test('independent file connections observe committed revision and catalog changes', () async {
    final initial = await first.getCatalogRevision();
    expect(initial, greaterThanOrEqualTo(0));
    expect(await second.getCatalogRevision(), initial);
    final track = _track('download-owner');
    await first.upsertTracks([track]);
    final written = await first.getCatalogRevision();
    expect(written, greaterThan(initial));
    final visible = await second.getCatalogSnapshot();
    expect(visible.revision, written);
    expect(visible.tracks.single.id, track.id);
    await second.setFavorite(track.id, true);
    final favoriteRevision = await second.getCatalogRevision();
    expect(favoriteRevision, greaterThan(written));
    final reflected = await first.getCatalogSnapshot();
    expect(reflected.revision, favoriteRevision);
    expect(reflected.favoriteIds, {track.id});
    _expectLinked(reflected);
  });

  test('closing one file connection leaves the other writable and revision persists after reopening', () async {
    final track = _track('surviving-owner');
    await first.upsertTracks([track]);
    final beforeClose = await second.getCatalogRevision();
    await closeConnection(first);
    await second.setFavorite(track.id, true);
    await second.createPlaylistWithTracks('Surviving connection', [track.id]);
    await second.recordPlayback(
      track.id,
      positionMs: 4567,
      incrementPlayCount: true,
    );
    final committed = await second.getCatalogSnapshot();
    expect(committed.revision, greaterThan(beforeClose));
    expect(committed.favoriteIds, {track.id});
    expect(committed.playlists.single.trackIds, [track.id]);
    await closeConnection(second);
    first = await openConnection();
    second = await openConnection();
    expect(
      _snapshotValue(await first.getCatalogSnapshot()),
      _snapshotValue(committed),
    );
    expect(await second.getCatalogRevision(), committed.revision);
    expect(await first.getLastPositionMs(track.id), 4567);
    expect((await second.getRecentHistory()).single.playCount, 1);
    await first.upsertTracks([
      track.copyWith(title: 'Still independently writable'),
    ]);
    expect(await second.getCatalogRevision(), greaterThan(committed.revision));
  });

  test('catalog snapshots and nested playlist items are immutable committed copies', () async {
    final a = _track('a');
    final b = _track('b');
    await first.upsertTracks([a, b]);
    await first.setFavorite(a.id, true);
    final playlistId = await first.createPlaylistWithTracks('Original order', [
      b.id,
      a.id,
    ]);
    final before = await second.getCatalogSnapshot();
    final value = _snapshotValue(before);
    expect(() => before.tracks.clear(), throwsUnsupportedError);
    expect(() => before.favoriteIds.add(b.id), throwsUnsupportedError);
    expect(() => before.playlists.clear(), throwsUnsupportedError);
    expect(
      () => before.playlists.single.trackIds.add('offline:missing'),
      throwsUnsupportedError,
    );
    await first.upsertTracks([a.copyWith(title: 'Changed after snapshot')]);
    await first.setFavorite(b.id, true);
    await first.setPlaylistTrackOrder(playlistId, [a.id, b.id]);
    expect(_snapshotValue(before), value);
    final after = await second.getCatalogSnapshot();
    expect(after.revision, greaterThan(before.revision));
    expect(after.favoriteIds, {a.id, b.id});
    expect(after.playlists.single.trackIds, [a.id, b.id]);
    expect(
      after.tracks.singleWhere((track) => track.id == a.id).title,
      'Changed after snapshot',
    );
    _expectLinked(before);
    _expectLinked(after);
  });

  test('repository reload preserves raw source identities and associations from one snapshot', () async {
    final cloud = _track('same-audio', type: MusicSourceType.cloud115);
    final offline = _track('same-audio');
    final local = _track('folder-audio', type: MusicSourceType.local);
    await first.upsertTracks([cloud, offline, local]);
    await first.setFavorite(offline.id, true);
    await first.createPlaylistWithTracks('Separate identities', [
      offline.id,
      cloud.id,
      local.id,
    ]);
    final gateway = _CatalogGateway();
    final repo = repository(second, gateway);
    final snapshot = await repo.loadCatalogSnapshot();
    expect(snapshot.tracks.map((track) => track.id).toSet(), {
      cloud.id,
      offline.id,
      local.id,
    });
    expect(snapshot.favoriteIds, {offline.id});
    expect(snapshot.playlists.single.trackIds, [
      offline.id,
      cloud.id,
      local.id,
    ]);
    expect(snapshot.revision, await first.getCatalogRevision());
    expect(gateway.registered, [cloud.id]);
    expect(
      () => snapshot.playlists.single.trackIds.clear(),
      throwsUnsupportedError,
    );
    _expectLinked(snapshot);
  });

  test('row triggers advance revision for out-of-band inserts updates deletes and cascades', () async {
    final raw = await rawConnection();
    final track = _track('trigger-track');
    var previous = await second.getCatalogRevision();
    Future<void> changed(Future<void> Function() mutate) async {
      await mutate();
      final revision = await second.getCatalogRevision();
      expect(revision, greaterThan(previous));
      previous = revision;
    }

    await changed(
      () async => raw.insert('music_track', {
        'id': track.id,
        'source_id': track.sourceId,
        'source_type': track.sourceType.name,
        'title': track.title,
        'updated_at': 1,
      }),
    );
    await changed(
      () async => raw.update(
        'music_track',
        {'title': 'Raw update'},
        where: 'id = ?',
        whereArgs: [track.id],
      ),
    );
    await changed(
      () async =>
          raw.insert('favorite', {'track_id': track.id, 'created_at': 1}),
    );
    await changed(
      () async => raw.update(
        'favorite',
        {'created_at': 2},
        where: 'track_id = ?',
        whereArgs: [track.id],
      ),
    );
    await changed(() async => raw.delete('favorite'));
    int playlistId = 0;
    await changed(() async {
      playlistId = await raw.insert('playlist', {
        'name': 'Raw list',
        'created_at': 1,
        'updated_at': 1,
      });
    });
    await changed(
      () async => raw.update(
        'playlist',
        {'name': 'Renamed'},
        where: 'id = ?',
        whereArgs: [playlistId],
      ),
    );
    await changed(
      () async => raw.insert('playlist_item', {
        'playlist_id': playlistId,
        'track_id': track.id,
        'position': 0,
      }),
    );
    await changed(
      () async => raw.update(
        'playlist_item',
        {'position': 1},
        where: 'playlist_id = ?',
        whereArgs: [playlistId],
      ),
    );
    await changed(() async => raw.delete('playlist_item'));
    await changed(
      () async => raw.insert('play_history', {
        'track_id': track.id,
        'last_position_ms': 100,
        'play_count': 1,
        'last_played_at': 1,
      }),
    );
    await changed(
      () async => raw.update(
        'play_history',
        {'last_position_ms': 200},
        where: 'track_id = ?',
        whereArgs: [track.id],
      ),
    );
    await changed(() async => raw.delete('play_history'));
    await changed(
      () async =>
          raw.delete('playlist', where: 'id = ?', whereArgs: [playlistId]),
    );
    await first.setFavorite(track.id, true);
    await first.createPlaylistWithTracks('Cascaded items', [track.id]);
    await first.recordPlayback(track.id);
    previous = await second.getCatalogRevision();
    await changed(
      () async =>
          raw.delete('music_track', where: 'id = ?', whereArgs: [track.id]),
    );
    final empty = await second.getCatalogSnapshot();
    expect(empty.tracks, isEmpty);
    expect(empty.favoriteIds, isEmpty);
    expect(empty.playlists.single.trackIds, isEmpty);
    expect(await second.getRecentHistory(), isEmpty);
    expect(await raw.rawQuery('PRAGMA foreign_key_check'), isEmpty);
  });

  test('a failed late source sync rolls back revision tracks migrated links and history together', () async {
    final keep = _track('keep');
    final old = _track('old-identity');
    final doomed = _track('abort-delete');
    await first.upsertTracks([keep, old, doomed]);
    await first.setFavorites([keep.id, old.id, doomed.id], true);
    await first.createPlaylistWithTracks('Saved order', [
      doomed.id,
      old.id,
      keep.id,
    ]);
    for (final track in [keep, old, doomed]) {
      await first.recordPlayback(
        track.id,
        positionMs: track.id.length * 100,
        incrementPlayCount: true,
      );
    }
    final raw = await rawConnection();
    final beforeRows = await allRows(raw);
    final before = await second.getCatalogSnapshot();
    await raw.execute('''
      CREATE TRIGGER fixture_reject_late_sync BEFORE DELETE ON music_track
      WHEN OLD.id = '${doomed.id}'
      BEGIN SELECT RAISE(ABORT, 'fixture late sync failure'); END
    ''');
    final replacement = old.copyWith(
      id: 'offline:replacement',
      title: 'New identity',
    );
    Future<void> sync() => first.syncTracksForSource(
      MusicSourceType.offline,
      [keep.copyWith(title: 'Uncommitted metadata'), replacement],
      trackIdMigrations: {old.id: replacement.id},
    );
    await expectLater(sync(), throwsA(isA<DatabaseException>()));
    expect(await first.getCatalogRevision(), before.revision);
    expect(await second.getCatalogRevision(), before.revision);
    expect(
      _snapshotValue(await second.getCatalogSnapshot()),
      _snapshotValue(before),
    );
    expect(await allRows(raw), beforeRows);
    expect(await second.getTrackById(replacement.id), isNull);
    expect(await raw.rawQuery('PRAGMA foreign_key_check'), isEmpty);
    await raw.execute('DROP TRIGGER fixture_reject_late_sync');
    await sync();
    final after = await second.getCatalogSnapshot();
    expect(after.revision, greaterThan(before.revision));
    expect(after.favoriteIds, {keep.id, replacement.id});
    expect(after.playlists.single.trackIds, [replacement.id, keep.id]);
    expect(await second.getLastPositionMs(replacement.id), old.id.length * 100);
    expect(await second.getTrackById(doomed.id), isNull);
    _expectLinked(after);
  });

  test(
    'v3 migration preserves the complete native schema and saved associations',
    () async {
      final local = _track(
        'pinned-local',
        type: MusicSourceType.local,
      ).copyWith(localIdentityPinned: true);
      final cloud = _track('cloud', type: MusicSourceType.cloud115);
      final offline = _track('download');
      await first.initializeLocalSources(['/catalog']);
      await first.upsertTracks([local, cloud, offline]);
      await first.setFavorites([local.id, offline.id], true);
      await first.createPlaylistWithTracks('Before migration', [
        cloud.id,
        offline.id,
        local.id,
      ]);
      await first.recordPlayback(
        local.id,
        positionMs: 23456,
        incrementPlayCount: true,
      );
      await first.recordPlayback(
        offline.id,
        positionMs: 34567,
        incrementPlayCount: true,
      );
      await closeConnection(first);
      await closeConnection(second);
      final raw = await rawConnection();
      final beforeRows = await allRows(raw);
      final triggers = await raw.rawQuery(
        "SELECT name FROM sqlite_master WHERE type = 'trigger' AND sql LIKE '%library_catalog_state%'",
      );
      expect(triggers, hasLength(21));
      await raw.transaction((txn) async {
        await _removeRestoreSchema(txn);
        for (final trigger in triggers) {
          final name = (trigger['name'] as String).replaceAll('"', '""');
          await txn.execute('DROP TRIGGER IF EXISTS "$name"');
        }
        await txn.execute('DROP TABLE library_catalog_state');
        await txn.execute('DROP TABLE backup_origin');
        await txn.execute('PRAGMA user_version = 3');
      });
      expect(await raw.getVersion(), 3);
      expect(await allRows(raw), _withoutRestoreColumns(beforeRows));
      await raw.close();
      rawConnections.remove(raw);
      first = await openConnection();
      second = await openConnection();
      final inspect = await rawConnection();
      expect(await inspect.getVersion(), 9);
      expect(
        (await inspect.rawQuery('PRAGMA journal_mode')).single.values.single,
        'wal',
      );
      expect(
        (await inspect.query('library_catalog_state')).single['singleton'],
        1,
      );
      expect(await allRows(inspect), beforeRows);
      final migrated = await second.getCatalogSnapshot();
      expect(migrated.revision, greaterThanOrEqualTo(0));
      expect(migrated.favoriteIds, {local.id, offline.id});
      expect(migrated.playlists.single.trackIds, [
        cloud.id,
        offline.id,
        local.id,
      ]);
      expect(await first.getLastPositionMs(local.id), 23456);
      expect(await second.getLastPositionMs(offline.id), 34567);
      expect(
        (await first.getLocalLibrarySnapshot()).reservedIdentityIds,
        contains(local.id),
      );
      await first.renamePlaylist(
        migrated.playlists.single.id,
        'After migration',
      );
      expect(await second.getCatalogRevision(), greaterThan(migrated.revision));
      expect(await inspect.rawQuery('PRAGMA foreign_key_check'), isEmpty);
      _expectLinked(migrated);
    },
  );

  test('concurrent independent favorite edits and offline sync retain stable associations', () async {
    final cloud = _track('cloud-kept', type: MusicSourceType.cloud115);
    final local = _track('local-kept', type: MusicSourceType.local);
    final offline = _track('offline-kept');
    await first.upsertTracks([cloud, local, offline]);
    await first.setFavorite(cloud.id, true);
    await first.createPlaylistWithTracks('Keep all sources', [
      offline.id,
      cloud.id,
      local.id,
    ]);
    await first.recordPlayback(
      offline.id,
      positionMs: 19876,
      incrementPlayCount: true,
    );
    final initial = await first.getCatalogRevision();
    final repo = repository(second, _CatalogGateway());
    final start = Completer<void>();
    final edits = () async {
      await start.future;
      for (var round = 0; round < 20; round++) {
        await first.setFavorite(offline.id, round.isOdd);
        await first.setFavorite(local.id, true);
      }
    }();
    final syncs = () async {
      await start.future;
      for (var round = 0; round < 20; round++) {
        await repo.syncOfflineTracks([
          offline.copyWith(title: 'Synced $round'),
          _track('new-$round'),
        ]);
      }
    }();
    start.complete();
    await Future.wait([edits, syncs]);
    final snapshot = await first.getCatalogSnapshot();
    expect(snapshot.revision, greaterThan(initial));
    expect(snapshot.favoriteIds, {cloud.id, local.id, offline.id});
    expect(snapshot.playlists.single.trackIds, [
      offline.id,
      cloud.id,
      local.id,
    ]);
    expect(
      snapshot.tracks.singleWhere((track) => track.id == offline.id).title,
      'Synced 19',
    );
    expect(snapshot.tracks.map((track) => track.id).toSet(), {
      cloud.id,
      local.id,
      offline.id,
      'offline:new-19',
    });
    expect(await second.getLastPositionMs(offline.id), 19876);
    expect((await second.getRecentHistory()).single.playCount, 1);
    expect(
      _snapshotValue(await repo.loadCatalogSnapshot()),
      _snapshotValue(snapshot),
    );
    final raw = await rawConnection();
    expect(await raw.rawQuery('PRAGMA foreign_key_check'), isEmpty);
    _expectLinked(snapshot);
  });

  test('snapshot revision tracks and links stay in one committed view during independent atomic swaps', () async {
    var current = _track('generation-0');
    await second.upsertTracks([current]);
    await second.setFavorite(current.id, true);
    await second.createPlaylistWithTracks('Atomic identity migration', [
      current.id,
    ]);
    await second.recordPlayback(
      current.id,
      positionMs: 7654,
      incrementPlayCount: true,
    );
    final committed = <int, String>{};
    committed[await second.getCatalogRevision()] = current.id;
    Future<void> swap(int generation) async {
      final next = _track('generation-$generation');
      // The real production source transaction inserts the next identity,
      // migrates every association and deletes its predecessor atomically.
      await second.syncTracksForSource(
        MusicSourceType.offline,
        [next],
        trackIdMigrations: {current.id: next.id},
      );
      committed[await second.getCatalogRevision()] = next.id;
      current = next;
    }

    final observed = <LibraryCatalogSnapshot>[];
    final start = Completer<void>();
    final writes = () async {
      await start.future;
      for (var generation = 1; generation <= 30; generation++) {
        await swap(generation);
      }
    }();
    final reads = () async {
      await start.future;
      for (var read = 0; read < 40; read++) {
        observed.add(await first.getCatalogSnapshot());
      }
    }();
    start.complete();
    await Future.wait([writes, reads]);
    observed.add(await first.getCatalogSnapshot());
    var previous = -1;
    for (final snapshot in observed) {
      final id = committed[snapshot.revision];
      expect(
        id,
        isNotNull,
        reason: 'Snapshot revision must identify a complete atomic swap',
      );
      expect(snapshot.revision, greaterThanOrEqualTo(previous));
      previous = snapshot.revision;
      expect(snapshot.tracks.single.id, id);
      expect(snapshot.favoriteIds, {id});
      expect(snapshot.playlists.single.trackIds, [id]);
      expect(snapshot.playlists.single.name, 'Atomic identity migration');
      _expectLinked(snapshot);
    }
    expect(observed.last.tracks.single.id, 'offline:generation-30');
    expect(await first.getLastPositionMs('offline:generation-30'), 7654);
    expect((await first.getRecentHistory()).single.playCount, 1);
  });

  test('BUSY raised after entering a source transaction never replays its provider callback', () async {
    final track = _track('entered-provider-error');
    await first.upsertTracks([track]);
    await first.setFavorite(track.id, true);
    await first.createPlaylistWithTracks('Keep provider state', [track.id]);
    await first.recordPlayback(
      track.id,
      positionMs: 9876,
      incrementPlayCount: true,
    );
    final raw = await rawConnection();
    final rows = await allRows(raw);
    final before = await second.getCatalogSnapshot();
    final failure = _EnteredProviderBusy();
    var calls = 0;
    await expectLater(
      first.syncTracksForSource(
        MusicSourceType.offline,
        [track.copyWith(title: 'Must wait for explicit retry')],
        isCancelled: () {
          calls++;
          throw failure;
        },
      ),
      throwsA(same(failure)),
    );
    expect(calls, 1);
    expect(await allRows(raw), rows);
    expect(
      _snapshotValue(await second.getCatalogSnapshot()),
      _snapshotValue(before),
    );
    await first.syncTracksForSource(MusicSourceType.offline, [
      track.copyWith(title: 'Explicit new request succeeded'),
    ]);
    expect(calls, 1);
    final after = await second.getCatalogSnapshot();
    expect(after.revision, greaterThan(before.revision));
    expect(after.tracks.single.title, 'Explicit new request succeeded');
    expect(after.favoriteIds, {track.id});
    expect(after.playlists.single.trackIds, [track.id]);
    expect(await second.getLastPositionMs(track.id), 9876);
  });

  test('an external BEGIN lock yields before mutation and permits exactly one favorite insert after COMMIT', () async {
    final track = _track('held-lock-success');
    await first.upsertTracks([track]);
    final before = await first.getCatalogRevision();
    final raw = await rawConnection();
    await raw.execute('BEGIN IMMEDIATE');
    var locked = true;
    try {
      var finished = false;
      final mutation = second
          .setFavorite(track.id, true)
          .then((_) => finished = true);
      final checked = expectLater(mutation, completes);
      await Future<void>.delayed(const Duration(milliseconds: 75));
      expect(finished, isFalse);
      expect(await raw.query('favorite'), isEmpty);
      expect(
        (await raw.query('library_catalog_state')).single['revision'],
        before,
      );
      await raw.execute('COMMIT');
      locked = false;
      await checked;
      expect(finished, isTrue);
      final after = await first.getCatalogSnapshot();
      expect(after.favoriteIds, {track.id});
      // Rejected BEGIN attempts must have no side effects: the one committed
      // favorite insertion accounts for the complete revision increase.
      expect(after.revision, before + 1);
      expect(await raw.query('favorite'), hasLength(1));
    } finally {
      if (locked) await raw.execute('ROLLBACK');
    }
  });

  test('an external lock exceeding the admission deadline leaves revision unchanged and allows a later explicit write', () async {
    final track = _track('held-lock-timeout');
    await first.upsertTracks([track]);
    final before = await first.getCatalogSnapshot();
    final raw = await rawConnection();
    final beforeRows = await allRows(raw);
    await raw.execute('BEGIN IMMEDIATE');
    var locked = true;
    try {
      final watch = Stopwatch()..start();
      await expectLater(
        second.setFavorite(track.id, true),
        throwsA(
          isA<DatabaseException>().having(
            (error) => (error.getResultCode() ?? -1) & 0xff,
            'SQLite primary result code',
            5,
          ),
        ),
      );
      expect(watch.elapsedMilliseconds, greaterThanOrEqualTo(4500));
      expect(watch.elapsedMilliseconds, lessThan(15000));
      expect(await allRows(raw), beforeRows);
      expect(
        (await raw.query('library_catalog_state')).single['revision'],
        before.revision,
      );
      await raw.execute('COMMIT');
      locked = false;
      expect(
        _snapshotValue(await first.getCatalogSnapshot()),
        _snapshotValue(before),
      );
      await second.setFavorite(track.id, true);
      final after = await first.getCatalogSnapshot();
      expect(after.favoriteIds, {track.id});
      expect(after.revision, before.revision + 1);
    } finally {
      if (locked) await raw.execute('ROLLBACK');
    }
  });
}
