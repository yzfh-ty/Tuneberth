import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:tuneberth/core/storage/music_database.dart';
import 'package:tuneberth/core/storage/music_database_snapshot.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';

MusicTrack _track(int index) => MusicTrack(
  id: '115:${index.toString().padLeft(3, '0')}',
  sourceId: '$index',
  sourceType: MusicSourceType.cloud115,
  title: '备份曲目 $index',
  artist: '演唱者',
  album: '专辑',
  albumArtist: '专辑演唱者',
  genre: 'Rock',
  year: 2026,
  trackNumber: index + 1,
  discNumber: 2,
  duration: const Duration(milliseconds: 123456),
  artwork: Uri.parse('https://art.invalid/cover.jpg'),
  fileName: '$index.flac',
  extension: 'flac',
  fileSize: 4096,
  sha1: 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
  pickCode: 'fixture-pick-code',
  parentId: 'directory',
  filePath: '/cloud/$index.flac',
  modifiedAt: 100,
  fileModifiedMicros: 100123456,
  bitrate: 900000,
  sampleRate: 48000,
  channels: 2,
  lyrics: '[00:01.00]歌词',
  coverPath: '/cache/cover.jpg',
  metadataLoaded: true,
);

void main() {
  late Directory directory;
  late String databasePath;
  late MusicDatabase database;
  late Database raw;
  late List<MusicDatabase> extraConnections;

  setUp(() async {
    extraConnections = [];
    directory = await Directory.systemTemp.createTemp('tuneberth-db-backup-');
    databasePath = p.join(directory.path, 'library.db');
    database = await MusicDatabase.open(customPath: databasePath);
    raw = await databaseFactoryFfi.openDatabase(
      databasePath,
      options: OpenDatabaseOptions(
        singleInstance: false,
        onConfigure: (connection) async {
          await connection.execute('PRAGMA foreign_keys = ON');
          await connection.execute('PRAGMA busy_timeout = 0');
        },
      ),
    );
  });

  tearDown(() async {
    for (final connection in extraConnections.reversed) {
      await connection.close();
    }
    await raw.close();
    await database.close();
    await directory.delete(recursive: true);
  });

  Future<Map<String, Object?>> storedRows() async => {
    for (final table in [
      'music_track',
      'favorite',
      'playlist',
      'playlist_item',
      'play_history',
      'library_catalog_state',
      'local_library_state',
      'local_identity_reservation',
    ])
      table: await raw.query(table),
  };

  final invalidTracks = <({String name, String column, Object? value})>[
    (
      name: 'unknown source',
      column: 'source_type',
      value: 'private-unknown-source',
    ),
    (name: 'negative duration', column: 'duration_ms', value: -1),
    (
      name: 'overflowing typed duration',
      column: 'duration_ms',
      value: 9223372036854775807,
    ),
    (name: 'noninteger duration', column: 'duration_ms', value: 1.5),
    (name: 'malformed artwork URI', column: 'artwork_uri', value: 'http://['),
    (
      name: 'noncanonical artwork URI',
      column: 'artwork_uri',
      value: 'https://EXAMPLE.invalid/private cover',
    ),
    (name: 'invalid metadata flag', column: 'metadata_loaded', value: 2),
    (name: 'invalid pinned flag', column: 'local_identity_pinned', value: -1),
    (name: 'noninteger flag', column: 'metadata_loaded', value: 1.5),
    (
      name: 'noninteger timestamp',
      column: 'updated_at',
      value: 'private-timestamp',
    ),
    (name: 'noninteger size', column: 'file_size', value: 'private-size'),
    (
      name: 'blob text',
      column: 'title',
      value: Uint8List.fromList([112, 114, 105, 118, 97, 116, 101]),
    ),
    // SQLite allows null in a non-INTEGER PRIMARY KEY unless NOT NULL is
    // explicit. A missing music identity is never an exportable default.
    (name: 'null identity', column: 'id', value: null),
  ];
  for (final invalid in invalidTracks) {
    test(
      'backup rejects ${invalid.name} without rewriting or disclosing stored data',
      () async {
        await database.upsertTracks([_track(0)]);
        await raw.update('music_track', {invalid.column: invalid.value});
        final before = await storedRows();
        await expectLater(
          database.getBackupSnapshot(),
          throwsA(
            isA<FormatException>().having(
              (error) => error.message,
              'safe message',
              '曲库备份数据无效，请修复数据后重试',
            ),
          ),
        );
        expect(await storedRows(), before);
      },
    );
  }

  test(
    'valid zero duration and flags retain their unknown or false semantics',
    () async {
      await database.upsertTracks([_track(0)]);
      await raw.update('music_track', {
        'duration_ms': 0,
        'duration_micros': null,
        'artwork_uri': '',
        'metadata_loaded': 0,
        'local_identity_pinned': 0,
      });
      final before = await storedRows();
      final snapshot = await database.getBackupSnapshot();
      final track = snapshot.tracks.single.track;
      expect(track.duration, isNull);
      expect(track.artwork, isNull);
      expect(track.metadataLoaded, isFalse);
      expect(track.localIdentityPinned, isFalse);
      expect(await storedRows(), before);
    },
  );

  final invalidRelations = <({String table, String column, Object value})>[
    (table: 'favorite', column: 'created_at', value: 'private-time'),
    (table: 'playlist', column: 'name', value: Uint8List.fromList([1, 2, 3])),
    (table: 'playlist_item', column: 'position', value: 1.5),
    (table: 'play_history', column: 'play_count', value: 'private-count'),
    (
      table: 'local_library_state',
      column: 'revision',
      value: 'private-revision',
    ),
    (table: 'local_library_state', column: 'roots_json', value: '["root",1]'),
    (
      table: 'local_identity_reservation',
      column: 'track_id',
      value: Uint8List.fromList([1, 2, 3]),
    ),
  ];
  for (final invalid in invalidRelations) {
    test(
      'backup validates ${invalid.table}.${invalid.column} instead of casting silently',
      () async {
        await database.upsertTracks([_track(0)]);
        await database.setFavorite(_track(0).id, true);
        await database.createPlaylistWithTracks('Existing', [_track(0).id]);
        await database.recordPlayback(_track(0).id);
        await raw.insert('local_identity_reservation', {'track_id': 'retired'});
        await raw.update(invalid.table, {invalid.column: invalid.value});
        final before = await storedRows();
        await expectLater(
          database.getBackupSnapshot(),
          throwsA(
            isA<FormatException>().having(
              (error) => error.message,
              'safe message',
              '曲库备份数据无效，请修复数据后重试',
            ),
          ),
        );
        expect(await storedRows(), before);
      },
    );
  }

  test('complete backup retains timestamps, sparse playlist positions, all history and deleted identity reservations', () async {
    await database.upsertTracks(List.generate(80, _track));
    await database.upsertTracks([
      MusicTrack(
        id: 'local:retired-opaque',
        sourceId: directory.path,
        sourceType: MusicSourceType.local,
        title: 'Retired pinned identity',
        filePath: p.join(directory.path, 'retired.flac'),
        localIdentityPinned: true,
      ),
    ]);
    await database.deleteTracksBySource(MusicSourceType.local);
    final roots = [
      p.join(directory.path, 'music'),
      'content://provider/tree/A',
    ];
    await database.setLocalSources(roots);
    await raw.transaction((transaction) async {
      final batch = transaction.batch();
      batch.update(
        'music_track',
        {'updated_at': 123456789},
        where: 'id = ?',
        whereArgs: [_track(0).id],
      );
      batch.insert('favorite', {'track_id': _track(0).id, 'created_at': 23});
      batch.insert('favorite', {'track_id': _track(79).id, 'created_at': 17});
      batch.insert('playlist', {
        'id': 4,
        'name': 'Saved order',
        'created_at': 31,
        'updated_at': 47,
      });
      batch.insert('playlist', {
        'id': 8,
        'name': 'Empty playlist',
        'created_at': 41,
        'updated_at': 43,
      });
      batch.insert('playlist_item', {
        'playlist_id': 4,
        'track_id': _track(79).id,
        'position': 40,
      });
      batch.insert('playlist_item', {
        'playlist_id': 4,
        'track_id': _track(1).id,
        'position': 4,
      });
      for (var index = 0; index < 80; index++) {
        batch.insert('play_history', {
          'track_id': _track(index).id,
          'last_position_ms': index * 123,
          'play_count': index + 1,
          'last_played_at': 1000 + index,
        });
      }
      await batch.commit(noResult: true);
    });
    final catalogRevision = await database.getCatalogRevision();
    final localRevision = (await database.getLocalLibrarySnapshot()).revision;
    expect((await database.getRecentHistory()).length, 50);

    final snapshot = await database.getBackupSnapshot();

    expect(snapshot.catalogRevision, catalogRevision);
    expect(snapshot.localRevision, localRevision);
    expect(snapshot.tracks.length, 80);
    expect(snapshot.tracks.first.updatedAtMillis, 123456789);
    final rich = snapshot.tracks.first.track;
    expect(rich.id, _track(0).id);
    expect(rich.albumArtist, '专辑演唱者');
    expect(rich.duration, const Duration(milliseconds: 123456));
    expect(rich.artwork, Uri.parse('https://art.invalid/cover.jpg'));
    expect(rich.fileModifiedMicros, 100123456);
    expect(rich.lyrics, '[00:01.00]歌词');
    expect(rich.coverPath, '/cache/cover.jpg');
    expect(rich.metadataLoaded, isTrue);
    expect(
      snapshot.favorites.map(
        (favorite) => [favorite.trackId, favorite.createdAtMillis],
      ),
      [
        [_track(0).id, 23],
        [_track(79).id, 17],
      ],
    );
    expect(
      snapshot.playlists.map(
        (playlist) => [
          playlist.id,
          playlist.name,
          playlist.createdAtMillis,
          playlist.updatedAtMillis,
        ],
      ),
      [
        [4, 'Saved order', 31, 47],
        [8, 'Empty playlist', 41, 43],
      ],
    );
    expect(
      snapshot.playlistItems.map(
        (item) => [item.playlistId, item.trackId, item.position],
      ),
      [
        [4, _track(1).id, 4],
        [4, _track(79).id, 40],
      ],
    );
    expect(snapshot.history.length, 80);
    for (var index = 0; index < 80; index++) {
      final history = snapshot.history[index];
      expect(
        [
          history.trackId,
          history.lastPositionMs,
          history.playCount,
          history.lastPlayedAtMillis,
        ],
        [_track(index).id, index * 123, index + 1, 1000 + index],
      );
    }
    expect(snapshot.localRoots, roots);
    expect(snapshot.reservedIdentityIds, {'local:retired-opaque'});
    expect(
      snapshot.tracks.any(
        (record) => record.track.id == 'local:retired-opaque',
      ),
      isFalse,
    );
    // Snapshot reads do not update track timestamps or either revision.
    expect(await database.getCatalogRevision(), catalogRevision);
    expect((await database.getLocalLibrarySnapshot()).revision, localRevision);
    expect(
      (await database.getBackupSnapshot()).tracks.first.updatedAtMillis,
      123456789,
    );
  });

  test('uninitialized and empty roots remain distinct, and returned collections are deeply immutable', () async {
    final untouched = await database.getBackupSnapshot();
    expect(untouched.localRoots, isNull);
    expect(untouched.localRevision, 0);
    expect(untouched.tracks, isEmpty);
    expect(untouched.history, isEmpty);
    expect(untouched.playlists, isEmpty);
    await database.initializeLocalSources([]);
    final initialized = await database.getBackupSnapshot();
    expect(initialized.localRoots, isEmpty);
    expect(initialized.localRevision, greaterThan(untouched.localRevision));
    final mutations = <void Function()>[
      () => initialized.tracks.clear(),
      () => initialized.favorites.clear(),
      () => initialized.playlists.clear(),
      () => initialized.playlistItems.clear(),
      () => initialized.history.clear(),
      () => initialized.localRoots!.add('unexpected'),
      () => initialized.reservedIdentityIds.add('unexpected'),
    ];
    for (final mutate in mutations) {
      expect(mutate, throwsUnsupportedError);
    }
    await database.setLocalSources([p.join(directory.path, 'new-root')]);
    await database.upsertTracks([_track(0)]);
    final next = await database.getBackupSnapshot();
    expect(next.tracks.length, 1);
    expect(initialized.tracks, isEmpty);
    expect(initialized.localRoots, isEmpty);
    expect(untouched.localRoots, isNull);
  });

  test('independent connection exports never mix catalog, history, roots or reservation generations', () async {
    await database.upsertTracks([_track(0)]);
    await database.setFavorite(_track(0).id, true);
    final playlistId = await database.createPlaylistWithTracks('generation-0', [
      _track(0).id,
    ]);
    await database.recordPlayback(_track(0).id);
    Future<void> writeGeneration(int generation) async {
      // Retrying is safe only before a transaction callback has entered. This
      // mirrors the production SQLite policy while using one real second
      // connection to publish an atomic multi-table fixture.
      while (true) {
        var entered = false;
        try {
          await raw.transaction((transaction) async {
            entered = true;
            await transaction.update('music_track', {
              'title': 'generation-$generation',
              'updated_at': generation,
            });
            await transaction.update('favorite', {'created_at': generation});
            await transaction.update('playlist', {
              'name': 'generation-$generation',
              'created_at': generation,
              'updated_at': generation,
            });
            await transaction.update('playlist_item', {'position': generation});
            await transaction.update('play_history', {
              'last_position_ms': generation,
              'play_count': generation,
              'last_played_at': generation,
            });
            await transaction.update('local_library_state', {
              'revision': generation,
              'roots_json': jsonEncode(['root-$generation']),
            });
            await transaction.delete('local_identity_reservation');
            await transaction.insert('local_identity_reservation', {
              'track_id': 'reserved-$generation',
            });
          });
          return;
        } on DatabaseException catch (error) {
          if (entered || error.getResultCode() != 5) rethrow;
          await Future<void>.delayed(const Duration(milliseconds: 1));
        }
      }
    }

    await writeGeneration(0);
    final reader = await MusicDatabase.open(customPath: databasePath);
    extraConnections.add(reader);
    final committed = <int, int>{await database.getCatalogRevision(): 0};
    final snapshots = <MusicDatabaseBackupSnapshot>[];
    final start = Completer<void>();
    final writes = () async {
      await start.future;
      for (var generation = 1; generation <= 25; generation++) {
        await writeGeneration(generation);
        committed[await database.getCatalogRevision()] = generation;
      }
    }();
    final reads = () async {
      await start.future;
      for (var read = 0; read < 35; read++) {
        snapshots.add(await reader.getBackupSnapshot());
      }
    }();
    start.complete();
    await Future.wait([writes, reads]);
    snapshots.add(await reader.getBackupSnapshot());
    var previousRevision = -1;
    for (final snapshot in snapshots) {
      final generation = committed[snapshot.catalogRevision];
      expect(generation, isNotNull);
      expect(snapshot.catalogRevision, greaterThanOrEqualTo(previousRevision));
      previousRevision = snapshot.catalogRevision;
      expect(snapshot.localRevision, generation);
      expect(snapshot.tracks.single.track.title, 'generation-$generation');
      expect(snapshot.tracks.single.updatedAtMillis, generation);
      expect(snapshot.favorites.single.createdAtMillis, generation);
      expect(snapshot.playlists.single.id, playlistId);
      expect(snapshot.playlists.single.name, 'generation-$generation');
      expect(snapshot.playlists.single.createdAtMillis, generation);
      expect(snapshot.playlists.single.updatedAtMillis, generation);
      expect(snapshot.playlistItems.single.position, generation);
      expect(snapshot.history.single.lastPositionMs, generation);
      expect(snapshot.history.single.playCount, generation);
      expect(snapshot.history.single.lastPlayedAtMillis, generation);
      expect(snapshot.localRoots, ['root-$generation']);
      expect(snapshot.reservedIdentityIds, {'reserved-$generation'});
    }
    expect(snapshots.last.localRevision, 25);
  });
}
