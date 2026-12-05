import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:tuneberth/core/storage/music_database.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/offline/data/offline_download_manager.dart';
import 'package:tuneberth/features/offline/domain/offline_download.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final invalidManifests = <String, String Function(_ManifestFixture)>{
    'corrupt JSON': (_) => '{invalid',
    'truncated JSON': (fixture) {
      final payload = jsonEncode(fixture.manifest);
      return payload.substring(0, payload.length - 7);
    },
    'unsupported schema': (fixture) =>
        jsonEncode({...fixture.manifest, 'version': 3}),
    'invalid entries container': (fixture) => jsonEncode({
      ...fixture.manifest,
      'entries': {'unexpected': true},
    }),
    'invalid record after a valid record': (fixture) => jsonEncode({
      ...fixture.manifest,
      'entries': [fixture.records.first, null],
    }),
    'duplicate stable identities': (fixture) => jsonEncode({
      ...fixture.manifest,
      'entries': [fixture.records.first, fixture.records.first],
    }),
    'record with a mismatched cache identity': (fixture) => jsonEncode({
      ...fixture.manifest,
      'entries': [
        fixture.records.first,
        {...fixture.records.last, 'id': 'f' * 64},
      ],
    }),
    'record with an invalid account': (fixture) => jsonEncode({
      ...fixture.manifest,
      'entries': [
        fixture.records.first,
        {...fixture.records.last, 'account': ''},
      ],
    }),
    'record with invalid track metadata': (fixture) => jsonEncode({
      ...fixture.manifest,
      'entries': [
        fixture.records.first,
        {...fixture.records.last, 'track': null},
      ],
    }),
    'completed record with a malformed content digest': (fixture) =>
        jsonEncode({
          ...fixture.manifest,
          'entries': [
            fixture.records.first,
            {...fixture.records.last, 'sha1': 'a' * 39},
          ],
        }),
    'completed record with a missing content digest': (fixture) => jsonEncode({
      ...fixture.manifest,
      'entries': [
        fixture.records.first,
        Map<String, Object?>.from(fixture.records.last)..remove('sha1'),
      ],
    }),
    for (final generation in <Object>[
      0,
      -1,
      9007199254740992,
      '7',
      1.5,
      true,
      <String, Object?>{},
    ])
      'record with invalid authorization generation $generation': (fixture) =>
          jsonEncode({
            ...fixture.manifest,
            'entries': [
              fixture.records.first,
              {...fixture.records.last, 'authorizationGeneration': generation},
            ],
          }),
  };

  for (final invalid in invalidManifests.entries) {
    test(
      '${invalid.key} cannot replace the manifest or reconcile a partial catalog',
      () async {
        final fixture = await _ManifestFixture.create();
        addTearDown(fixture.close);
        final original = utf8.encode(invalid.value(fixture));
        await fixture.manifestFile.writeAsBytes(original, flush: true);
        // A rejected snapshot cannot safely decide that a managed partial is
        // orphaned. Its bytes must remain available for manual recovery.
        final orphan = File(
          p.join(fixture.directory.path, '${'e' * 64}.flac.part'),
        );
        const partialBytes = [7, 8, 9, 10];
        await orphan.writeAsBytes(partialBytes, flush: true);
        final manager = fixture.newManager();

        await expectLater(manager.initialize(), throwsA(anything));

        expect(fixture.catalogCalls, 0);
        expect(await fixture.manifestFile.readAsBytes(), original);
        expect(await orphan.readAsBytes(), partialBytes);
        await fixture.expectRelationshipsPreserved();
        for (final track in fixture.offlineTracks) {
          expect(await File(track.filePath).readAsBytes(), fixture.audioBytes);
        }

        await manager.close();

        expect(
          await fixture.manifestFile.readAsBytes(),
          original,
          reason:
              'closing a failed initialization must not save a partial index',
        );
        expect(fixture.catalogCalls, 0);
        await fixture.expectRelationshipsPreserved();
      },
    );
  }

  test(
    'valid schema 1 restores the complete catalog with stable associations',
    () async {
      final fixture = await _ManifestFixture.create();
      addTearDown(fixture.close);
      await fixture.manifestFile.writeAsString(
        jsonEncode(fixture.manifest),
        flush: true,
      );
      final manager = fixture.newManager();

      await manager.initialize();

      expect(fixture.catalogCalls, 1);
      expect(manager.completedTracks.map((track) => track.id).toSet(), {
        for (final track in fixture.offlineTracks) track.id,
      });
      expect(manager.entries.every((entry) => entry.isComplete), isTrue);
      await fixture.expectRelationshipsPreserved();
      final restored =
          jsonDecode(await fixture.manifestFile.readAsString()) as Map;
      expect(restored['version'], 2);
      expect(restored['entries'] as List, hasLength(2));
    },
  );

  test(
    'valid schema 1 retains a verified repair placeholder in its catalog',
    () async {
      final fixture = await _ManifestFixture.create();
      addTearDown(fixture.close);
      fixture.records.last['status'] = 'failed';
      await File(fixture.offlineTracks.last.filePath).delete();
      await fixture.manifestFile.writeAsString(
        jsonEncode(fixture.manifest),
        flush: true,
      );
      final manager = fixture.newManager();

      await manager.initialize();

      expect(fixture.catalogCalls, 1);
      expect(manager.completedTracks, hasLength(1));
      expect(manager.entries, hasLength(2));
      expect(manager.entries.last.status, OfflineDownloadStatus.failed);
      await fixture.expectRelationshipsPreserved();
    },
  );
}

final class _ManifestFixture {
  _ManifestFixture(this.directory, this.database);

  final Directory directory;
  final MusicDatabase database;
  final audioBytes = List<int>.generate(128, (index) => index % 127);
  final records = <Map<String, Object?>>[];
  final offlineTracks = <MusicTrack>[];
  final managers = <OfflineDownloadManager>[];
  int catalogCalls = 0;
  late int playlistId;

  File get manifestFile => File(p.join(directory.path, 'manifest.json'));
  Map<String, Object?> get manifest => {'version': 1, 'entries': records};

  static Future<_ManifestFixture> create() async {
    final directory = await Directory.systemTemp.createTemp(
      'tuneberth_manifest_safety_',
    );
    final database = await MusicDatabase.openInMemory();
    final fixture = _ManifestFixture(directory, database);
    const account = 'manifest-account';
    final contentSha1 = sha1.convert(fixture.audioBytes).toString();
    for (var index = 1; index <= 2; index++) {
      final cloud = MusicTrack(
        id: '115:manifest-$index',
        sourceId: 'manifest-$index',
        sourceType: MusicSourceType.cloud115,
        title: '恢复测试 $index',
        fileName: 'manifest-$index.flac',
        extension: 'flac',
        fileSize: fixture.audioBytes.length,
        sha1: contentSha1,
        modifiedAt: 123,
      );
      final cacheId = sha256
          .convert(
            utf8.encode(
              jsonEncode([
                account,
                cloud.id,
                cloud.sha1,
                cloud.fileSize,
                cloud.modifiedAt,
              ]),
            ),
          )
          .toString();
      final file = File(p.join(directory.path, '$cacheId.flac'));
      await file.writeAsBytes(fixture.audioBytes, flush: true);
      fixture.records.add({
        'id': cacheId,
        'account': account,
        'status': 'completed',
        'received': fixture.audioBytes.length,
        'total': fixture.audioBytes.length,
        'sha1': contentSha1,
        'track': {
          'id': cloud.id,
          'sourceId': cloud.sourceId,
          'title': cloud.title,
          'fileName': cloud.fileName,
          'extension': cloud.extension,
          'fileSize': cloud.fileSize,
          'sha1': cloud.sha1,
          'modifiedAt': cloud.modifiedAt,
        },
      });
      fixture.offlineTracks.add(
        cloud.copyWith(
          id: 'offline:$cacheId',
          sourceType: MusicSourceType.offline,
          filePath: file.path,
        ),
      );
    }
    await database.upsertTracks(fixture.offlineTracks);
    await database.setFavorites(
      fixture.offlineTracks.map((track) => track.id),
      true,
    );
    fixture.playlistId = await database.createPlaylistWithTracks(
      '恢复顺序',
      fixture.offlineTracks.reversed.map((track) => track.id).toList(),
    );
    for (final track in fixture.offlineTracks) {
      await database.recordPlayback(
        track.id,
        positionMs: 4567,
        incrementPlayCount: true,
      );
    }
    return fixture;
  }

  OfflineDownloadManager newManager() {
    final manager = OfflineDownloadManager(
      directory: directory,
      accountId: () => null,
      sessionEpoch: () => 0,
      resolveSource: (_, _) => throw StateError('Network must not be used'),
      onCompletedTracksChanged: (tracks) async {
        catalogCalls++;
        await database.syncTracksForSource(MusicSourceType.offline, tracks);
      },
    );
    managers.add(manager);
    return manager;
  }

  Future<void> expectRelationshipsPreserved() async {
    final ids = {for (final track in offlineTracks) track.id};
    final rows = await database.getAllTracks();
    expect(rows.map((track) => track.id).toSet(), ids);
    expect(
      {for (final track in rows) track.id: track.filePath},
      {for (final track in offlineTracks) track.id: track.filePath},
    );
    expect(await database.getFavoriteIds(), ids);
    final playlists = await database.getPlaylists();
    expect(playlists.single.id, playlistId);
    expect(
      playlists.single.trackIds,
      offlineTracks.reversed.map((track) => track.id).toList(),
    );
    final history = await database.getRecentHistory();
    expect(history.map((entry) => entry.trackId).toSet(), ids);
    for (final entry in history) {
      expect(entry.lastPositionMs, 4567);
      expect(entry.playCount, 1);
    }
  }

  Future<void> close() async {
    for (final manager in managers.reversed) {
      await manager.close();
    }
    await database.close();
    await directory.delete(recursive: true);
  }
}
