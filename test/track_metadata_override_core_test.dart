import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:tuneberth/app/app_dependencies.dart';
import 'package:tuneberth/core/backup/backup_archive.dart';
import 'package:tuneberth/core/backup/backup_export_service.dart';
import 'package:tuneberth/core/backup/backup_restore_service.dart';
import 'package:tuneberth/core/storage/app_preferences.dart';
import 'package:tuneberth/core/storage/music_database.dart';
import 'package:tuneberth/features/library/domain/library_merge.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/library/domain/track_metadata_override.dart';
import 'package:tuneberth/features/playback/data/media_kit_playback_engine.dart';
import 'package:tuneberth/features/playback/domain/playback_source.dart';

const source = MusicTrack(
  id: 'local:metadata',
  sourceId: 'folder',
  sourceType: MusicSourceType.local,
  title: 'File title',
  artist: 'File artist',
  album: 'File album',
  albumArtist: 'File album artist',
  genre: 'File genre',
  year: 2020,
  trackNumber: 1,
  discNumber: 1,
  duration: Duration(seconds: 60),
  fileName: 'song.flac',
  extension: 'flac',
  fileSize: 123,
  sha1: 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
  filePath: '/fixture/song.flac',
  modifiedAt: 6,
  fileModifiedMicros: 6000000,
  metadataLoaded: true,
);
const labels = TrackMetadataOverride(
  sha1: 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
  byteSize: 123,
  title: 'User title',
  artist: '',
  album: 'User album',
  year: 0,
  trackNumber: 9,
  discNumber: 2,
);

class CountingEngine extends NoopPlaybackEngine {
  int loads = 0;
  @override
  Future<void> load(
    PlaybackSource value, {
    Duration position = Duration.zero,
  }) async {
    loads++;
    await super.load(value, position: position);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late MusicDatabase db;
  late AppPreferences preferences;
  setUp(() async {
    db = await MusicDatabase.openInMemory();
    SharedPreferences.setMockInitialValues({});
    preferences = await AppPreferences.load();
    await db.upsertTracks([source]);
  });
  tearDown(() => db.close());

  test('field-level overlays keep null, explicit empty and zero distinct', () {
    final effective = labels.apply(source);
    expect(effective.title, 'User title');
    expect(effective.artist, '');
    expect(effective.albumArtist, source.albumArtist);
    expect(effective.genre, source.genre);
    expect(effective.year, 0);
    expect(effective.trackNumber, 9);
    expect(effective.id, source.id);
    expect(effective.sha1, source.sha1);
    expect(source.title, 'File title');
    expect(TrackMetadataOverride.decode(labels.encode()), labels);
    expect(
      identical(labels.apply(source.copyWith(sha1: 'b' * 40)), source),
      isFalse,
    );
    final replaced = source.copyWith(sha1: 'b' * 40);
    expect(identical(labels.apply(replaced), replaced), isTrue);
  });

  test('successive overlays follow original source tags rather than prior user labels', () {
    final first = labels.apply(source);
    final second = TrackMetadataOverride(
      sha1: source.sha1,
      byteSize: source.fileSize,
      artist: 'Second user artist',
    ).apply(first);
    expect(second.title, source.title);
    expect(second.album, source.album);
    expect(second.year, source.year);
    expect(second.artist, 'Second user artist');
    expect(
      identical(TrackMetadataOverride.originalSourceOf(second), source),
      isTrue,
    );
    expect(first.title, 'User title');
    final reset = TrackMetadataOverride(
      sha1: source.sha1,
      byteSize: source.fileSize,
    ).apply(second);
    expect(identical(reset, source), isTrue);
    expect(
      identical(TrackMetadataOverride.originalSourceOf(source), source),
      isTrue,
    );
  });

  test('strict labels reject invalid fingerprints, text, numeric and unknown fields', () {
    for (final bad in [
      TrackMetadataOverride(sha1: 'unknown', byteSize: 123, title: 'x'),
      TrackMetadataOverride(sha1: source.sha1, byteSize: 0, title: 'x'),
      TrackMetadataOverride(sha1: source.sha1, byteSize: 123, year: -1),
      TrackMetadataOverride(
        sha1: source.sha1,
        byteSize: 123,
        discNumber: 10000,
      ),
      TrackMetadataOverride(
        sha1: source.sha1,
        byteSize: 123,
        title: 'x' * 4097,
      ),
      TrackMetadataOverride(sha1: source.sha1, byteSize: 123, title: '\ud800'),
    ]) {
      expect(bad.validate, throwsFormatException);
    }
    expect(
      () => TrackMetadataOverride.fromJson({
        ...labels.toJson(),
        'path': '/unknown',
      }),
      throwsFormatException,
    );
  });

  test(
    'oversized source identities cannot create unreadable user tag records',
    () async {
      for (final invalid in [
        source.copyWith(id: 'x' * 513),
        source.copyWith(fileSize: TrackMetadataOverride.maximumByteSize + 1),
      ]) {
        await expectLater(
          db.saveMetadataOverride(invalid, null, null),
          throwsA(isA<MetadataOverrideConflict>()),
        );
      }
      expect((await db.getCatalogSnapshot()).metadataOverrides, isEmpty);
    },
  );

  test('metadata edits cannot create fuzzy identity matches', () {
    final different = source.copyWith(
      id: 'local:other',
      title: 'Different recording',
      sha1: 'b' * 40,
    );
    final result = LibraryMerge.merge(
      [source, different],
      metadataOverrides: {
        different.id: TrackMetadataOverride(
          sha1: different.sha1,
          byteSize: 123,
          title: source.title,
        ),
      },
    );
    expect(result.tracks, hasLength(2));
    expect(
      LibraryMerge.merge(
        [source],
        keyword: 'User title',
        metadataOverrides: {source.id: labels},
      ).tracks,
      hasLength(1),
    );
    expect(
      LibraryMerge.merge(
        [source.copyWith(title: 'SourceTitleUnique')],
        keyword: 'SourceTitleUnique',
        metadataOverrides: {source.id: labels},
      ).tracks,
      isEmpty,
    );
  });

  test('atomic catalog commits user labels while all raw tag reads remain unchanged', () async {
    final before = await db.getCatalogSnapshot();
    await db.saveMetadataOverride(source, null, labels);
    final after = await db.getCatalogSnapshot();
    expect(after.revision, greaterThan(before.revision));
    expect(after.metadataOverrides[source.id], labels);
    expect(after.tracks.single.title, 'File title');
    expect((await db.getTrackById(source.id))!.artist, 'File artist');
    expect((await db.getEffectiveTrackById(source.id))!.title, 'User title');
    expect(() => after.metadataOverrides.clear(), throwsUnsupportedError);
    await db.upsertTracks([source.copyWith(genre: 'Fresh genre')]);
    expect((await db.getEffectiveTrackById(source.id))!.genre, 'Fresh genre');
    expect((await db.getEffectiveTrackById(source.id))!.title, 'User title');
  });

  test('unrelated history edits do not invalidate metadata CAS, source or label edits do', () async {
    await db.recordPlayback(
      source.id,
      positionMs: 1000,
      incrementPlayCount: true,
    );
    await db.saveMetadataOverride(source, null, labels);
    await expectLater(
      db.saveMetadataOverride(source, null, labels),
      throwsA(isA<MetadataOverrideConflict>()),
    );
    await db.upsertTracks([source.copyWith(title: 'New file title')]);
    await expectLater(
      db.saveMetadataOverride(source, labels, null),
      throwsA(isA<MetadataOverrideConflict>()),
    );
    expect((await db.getEffectiveTrackById(source.id))!.title, 'User title');
  });

  test(
    'replacing bytes at the same ID never inherits old labels or exports them',
    () async {
      await db.saveMetadataOverride(source, null, labels);
      final replacement = source.copyWith(sha1: 'b' * 40, title: 'Replacement');
      await db.upsertTracks([replacement]);
      expect((await db.getCatalogSnapshot()).metadataOverrides, isEmpty);
      expect((await db.getBackupSnapshot()).metadataOverrides, isEmpty);
      expect((await db.getEffectiveTrackById(source.id))!.title, 'Replacement');
      await expectLater(
        db.saveMetadataOverride(source, labels, null),
        throwsA(isA<MetadataOverrideConflict>()),
      );
      await db.saveMetadataOverride(
        replacement,
        null,
        TrackMetadataOverride(
          sha1: replacement.sha1,
          byteSize: 123,
          title: 'New user label',
        ),
      );
      expect(
        (await db.getEffectiveTrackById(source.id))!.title,
        'New user label',
      );
    },
  );

  test(
    'identity migration carries user fields before deleting the old source',
    () async {
      await db.saveMetadataOverride(source, null, labels);
      final moved = source.copyWith(
        id: 'local:moved',
        filePath: '/fixture/moved/song.flac',
      );
      await db.syncTracksForSource(
        MusicSourceType.local,
        [moved],
        trackIdMigrations: {source.id: moved.id},
      );
      final snapshot = await db.getCatalogSnapshot();
      expect(snapshot.metadataOverrides, {moved.id: labels});
      expect((await db.getEffectiveTrackById(moved.id))!.title, 'User title');
      expect(await db.getTrackById(source.id), isNull);
    },
  );

  test('target labels and explicit reset win when aliases merge', () async {
    final target = source.copyWith(id: 'local:target');
    await db.upsertTracks([target]);
    await db.saveMetadataOverride(source, null, labels);
    final own = TrackMetadataOverride(
      sha1: source.sha1,
      byteSize: 123,
      title: 'Destination label',
    );
    await db.saveMetadataOverride(target, null, own);
    await db.saveMetadataOverride(target, own, null);
    await db.syncTracksForSource(
      MusicSourceType.local,
      [target],
      trackIdMigrations: {source.id: target.id},
    );
    expect((await db.getCatalogSnapshot()).metadataOverrides, isEmpty);
    expect(
      (await db.getBackupSnapshot()).metadataOverrides.single.value.isEmpty,
      isTrue,
    );
    expect((await db.getEffectiveTrackById(target.id))!.title, target.title);
  });

  test(
    'backup v4 roundtrip preserves source tags and independent overrides',
    () async {
      await db.saveMetadataOverride(source, null, labels);
      final archive = await BackupExportService(
        database: db,
        preferences: preferences,
      ).capture();
      const codec = BackupArchiveCodec();
      final bytes = codec.encode(archive);
      expect(jsonDecode(utf8.decode(bytes))['version'], 4);
      final decoded = codec.decode(bytes);
      expect(decoded.database.tracks.single.track.title, 'File title');
      expect(decoded.database.metadataOverrides.single.value, labels);
      expect(codec.legacyVersionBytes(decoded), isEmpty);
      expect(codec.previousVersionBytes(decoded), isNull);
    },
  );

  test('v3 archives read exactly without override fields', () async {
    final archive = await BackupExportService(
      database: db,
      preferences: preferences,
    ).capture();
    const codec = BackupArchiveCodec();
    final old = codec.legacyVersionBytes(archive).first;
    expect(jsonDecode(utf8.decode(old))['version'], 3);
    expect(codec.decode(old).database.metadataOverrides, isEmpty);
  });

  test('restore remaps labels, keeps raw tags and does not revive an explicit reset', () async {
    await db.saveMetadataOverride(source, null, labels);
    final exporter = BackupExportService(
      database: db,
      preferences: preferences,
    );
    final archive = await exporter.capture();
    final destination = await MusicDatabase.openInMemory();
    addTearDown(destination.close);
    final service = BackupRestoreService(
      database: destination,
      preferences: preferences,
    );
    await service.apply(await service.preview(archive));
    final saved = (await destination.getCatalogSnapshot()).tracks.single;
    expect(saved.sourceType, MusicSourceType.unresolved);
    expect(saved.title, 'File title');
    expect(
      (await destination.getEffectiveTrackById(saved.id))!.title,
      'User title',
    );
    await destination.saveMetadataOverride(saved, labels, null);
    final newerEnvelope = await BackupExportService(
      database: db,
      preferences: preferences,
      clock: () =>
          DateTime.fromMillisecondsSinceEpoch(archive.createdAtMillis + 1),
    ).capture();
    await service.apply(await service.preview(newerEnvelope));
    expect(
      (await destination.getEffectiveTrackById(saved.id))!.title,
      'File title',
    );
    expect(
      (await destination.getBackupSnapshot())
          .metadataOverrides
          .single
          .value
          .isEmpty,
      isTrue,
    );
  });

  test(
    'restore maintenance fences metadata writes across connections',
    () async {
      final lease = await db.acquireBackupRestoreMaintenance(
        bootId: 'metadata-test',
        connectionId: 'test',
        nonce: 'one',
      );
      await expectLater(
        db.saveMetadataOverride(source, null, labels),
        throwsA(
          predicate(
            (e) => e.toString().contains('Backup restore requires recovery'),
          ),
        ),
      );
      expect((await db.getCatalogSnapshot()).metadataOverrides, isEmpty);
      await db.releaseBackupRestoreMaintenance(lease);
      await db.saveMetadataOverride(source, null, labels);
      expect((await db.getEffectiveTrackById(source.id))!.title, 'User title');
    },
  );

  test('accepted metadata save finishes when its UI graph retires before queue execution', () async {
    final deps = AppDependencies.createInMemory(
      database: db,
      preferences: preferences,
    );
    addTearDown(deps.dispose);
    await deps.libraryController.initialize();
    final saving = deps.libraryController.saveMetadataOverride(
      source,
      null,
      labels,
    );
    deps.libraryController.beginRetirement();
    await saving;
    expect((await db.getEffectiveTrackById(source.id))!.title, 'User title');
    await expectLater(
      () => deps.libraryController.saveMetadataOverride(source, labels, null),
      throwsStateError,
    );
  });

  test('live metadata changes refresh the playing queue without loading audio again', () async {
    final directory = await Directory.systemTemp.createTemp(
      'metadata-playing-',
    );
    addTearDown(() => directory.delete(recursive: true));
    final file = await File('${directory.path}/source.flac')
        .writeAsBytes(List.filled(123, 1));
    final playable = source.copyWith(filePath: file.path);
    await db.upsertTracks([playable]);
    final engine = CountingEngine();
    final deps = AppDependencies.createInMemory(
      database: db,
      preferences: preferences,
      playbackEngine: engine,
    );
    addTearDown(deps.dispose);
    await deps.libraryController.initialize();
    await deps.playbackCoordinator.playQueue([playable]);
    expect(deps.playbackCoordinator.isPlaying, isTrue);
    await deps.playbackCoordinator.seek(const Duration(seconds: 12));
    final loads = engine.loads;
    await deps.libraryController.saveMetadataOverride(playable, null, labels);
    expect(deps.playbackCoordinator.currentTrack!.title, 'User title');
    expect(deps.playbackCoordinator.currentTrack!.artist, '');
    expect(deps.playbackCoordinator.isPlaying, isTrue);
    expect(deps.playbackCoordinator.position, const Duration(seconds: 12));
    expect(engine.loads, loads);
    expect(deps.libraryController.rawTracks.single.title, 'File title');
  });

  test(
    'two independent SQLite readers observe a complete label revision',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'metadata-snapshot-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final one = await MusicDatabase.open(
        customPath: '${directory.path}/library.sqlite',
      );
      final two = await MusicDatabase.open(
        customPath: '${directory.path}/library.sqlite',
      );
      addTearDown(one.close);
      addTearDown(two.close);
      await one.upsertTracks([source]);
      final old = await two.getCatalogSnapshot();
      await one.saveMetadataOverride(source, null, labels);
      final next = await two.getCatalogSnapshot();
      expect(next.revision, greaterThan(old.revision));
      expect(next.tracks.single.title, 'File title');
      expect(next.metadataOverrides[source.id], labels);
      final lease = await one.acquireBackupRestoreMaintenance(
        bootId: 'cross-reader',
        connectionId: 'one',
        nonce: 'one',
      );
      await expectLater(
        two.saveMetadataOverride(source, labels, null),
        throwsA(
          predicate(
            (error) =>
                error.toString().contains('Backup restore requires recovery'),
          ),
        ),
      );
      await one.releaseBackupRestoreMaintenance(lease);
    },
  );

  test('rescanning the same file preserves labels without caching them as file tags', () async {
    final directory = await Directory.systemTemp.createTemp('metadata-scan-');
    addTearDown(() => directory.delete(recursive: true));
    final file = await File(p.join(directory.path, 'file-title.wav'))
        .writeAsBytes([1, 2, 3]);
    final deps = AppDependencies.createInMemory(
      database: db,
      preferences: preferences,
    );
    addTearDown(deps.dispose);
    await deps.libraryController.initialize();
    await deps.audioFiles.openPaths([file.path]);
    final raw = deps.libraryController.rawTracks.firstWhere(
      (track) => track.filePath == file.path,
    );
    final overlay = TrackMetadataOverride(
      sha1: raw.sha1,
      byteSize: raw.fileSize,
      title: 'User scan label',
    );
    await deps.libraryController.saveMetadataOverride(raw, null, overlay);
    await deps.audioFiles.openPaths([file.path]);
    final after = (await db.getTrackById(raw.id))!;
    expect(after.title, raw.title);
    expect(deps.playbackCoordinator.currentTrack!.title, 'User scan label');
    await file.writeAsBytes([4, 5, 6]);
    await file.setLastModified(DateTime.now().add(const Duration(seconds: 2)));
    await deps.audioFiles.openPaths([file.path]);
    expect(
      (await db.getCatalogSnapshot()).metadataOverrides.containsKey(raw.id),
      isFalse,
    );
    expect(
      (await db.getTrackById(raw.id))!.sha1,
      sha1.convert([4, 5, 6]).toString(),
    );
  });

  test('fresh cloud enrichment updates source tags while independent labels stay active', () async {
    final cloud = source.copyWith(
      id: '115:metadata',
      sourceId: 'metadata',
      sourceType: MusicSourceType.cloud115,
      filePath: '',
      pickCode: 'bound-code',
      parentId: 'folder',
    );
    await db.upsertTracks([cloud]);
    await db.saveMetadataOverride(cloud, null, labels);
    final enriched = cloud.copyWith(
      title: 'Fresh cloud title',
      albumArtist: 'Fresh cloud album artist',
    );
    expect(await db.updateCloudMetadataIfUnchanged(cloud, enriched), isTrue);
    expect((await db.getTrackById(cloud.id))!.title, 'Fresh cloud title');
    final effective = (await db.getEffectiveTrackById(cloud.id))!;
    expect(effective.title, 'User title');
    expect(effective.albumArtist, 'Fresh cloud album artist');
  });

  test(
    'media relink transaction transfers labels without changing source tags',
    () async {
      await db.saveMetadataOverride(source, null, labels);
      final archive = await BackupExportService(
        database: db,
        preferences: preferences,
      ).capture();
      final destination = await MusicDatabase.openInMemory();
      addTearDown(destination.close);
      final restore = BackupRestoreService(
        database: destination,
        preferences: preferences,
      );
      await restore.apply(await restore.preview(archive));
      final missing = (await destination.getCatalogSnapshot()).tracks.single;
      final target = source.copyWith(
        id: 'local:relinked',
        sourceId: 'current-folder',
        filePath: '/current/song.flac',
      );
      await destination.upsertTracks([target]);
      await destination.commitRestoredMediaRelink(
        expectedCatalogRevision: await destination.getCatalogRevision(),
        missingTrack: missing,
        selectedTarget: target,
      );
      expect(await destination.getTrackById(missing.id), isNull);
      expect((await destination.getTrackById(target.id))!.title, 'File title');
      expect(
        (await destination.getEffectiveTrackById(target.id))!.title,
        'User title',
      );
    },
  );

  test(
    'schema 8 upgrades without metadata loss and labels survive reopening',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'metadata-upgrade-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final path = '${directory.path}/library.sqlite';
      var connection = await MusicDatabase.open(customPath: path);
      await connection.upsertTracks([source]);
      await connection.setFavorite(source.id, true);
      final before = await connection.getCatalogSnapshot();
      await connection.close();
      final old = await databaseFactoryFfi.openDatabase(
        path,
        options: OpenDatabaseOptions(singleInstance: false),
      );
      await old.execute('DROP TABLE track_metadata_override');
      await old.setVersion(8);
      await old.close();
      connection = await MusicDatabase.open(customPath: path);
      final migrated = await connection.getCatalogSnapshot();
      expect(migrated.revision, before.revision);
      expect(migrated.favoriteIds, before.favoriteIds);
      expect(migrated.tracks.single.title, 'File title');
      expect(migrated.metadataOverrides, isEmpty);
      await connection.saveMetadataOverride(source, null, labels);
      await connection.close();
      connection = await MusicDatabase.open(customPath: path);
      addTearDown(() => connection.close());
      expect(
        (await connection.getEffectiveTrackById(source.id))!.title,
        'User title',
      );
      expect((await connection.getTrackById(source.id))!.title, 'File title');
    },
  );

  test('archive rejects orphan or mismatched user label identities after checksum verification', () async {
    await db.saveMetadataOverride(source, null, labels);
    final archive = await BackupExportService(
      database: db,
      preferences: preferences,
    ).capture();
    const codec = BackupArchiveCodec();
    final encoded = codec.encode(archive);
    for (final mismatch in ['trackId', 'sha1']) {
      final envelope = jsonDecode(utf8.decode(encoded)) as Map;
      final payload = jsonDecode(envelope['payload'] as String) as Map;
      final record =
          (((payload['database'] as Map)['metadataOverrides'] as List).single)
              as Map;
      if (mismatch == 'trackId') {
        record['trackId'] = 'local:missing';
      } else {
        (record['value'] as Map)['sha1'] = 'b' * 40;
      }
      final text = jsonEncode(payload);
      envelope['payload'] = text;
      envelope['sha256'] = sha256.convert(utf8.encode(text)).toString();
      expect(
        () => codec.decode(utf8.encode(jsonEncode(envelope))),
        throwsA(
          isA<BackupArchiveException>().having(
            (e) => e.reason,
            'reason',
            BackupArchiveFailure.invalid,
          ),
        ),
      );
    }
  });
}
