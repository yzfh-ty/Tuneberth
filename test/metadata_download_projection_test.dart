import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tuneberth/app/app_dependencies.dart';
import 'package:tuneberth/app/app_download_commands.dart';
import 'package:tuneberth/core/storage/app_preferences.dart';
import 'package:tuneberth/core/storage/music_database.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/library/domain/track_metadata_override.dart';
import 'package:tuneberth/features/offline/data/offline_download_manager.dart';
import 'package:tuneberth/features/offline/domain/offline_downloads.dart';
import 'package:tuneberth/features/offline/domain/offline_download.dart';
import 'package:tuneberth/features/playback/domain/playback_source.dart';

const raw = MusicTrack(
  id: '115:projection',
  sourceId: 'projection',
  sourceType: MusicSourceType.cloud115,
  title: 'File title',
  artist: 'File artist',
  fileName: 'song.flac',
  extension: 'flac',
  fileSize: 123,
  sha1: 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
  pickCode: 'bound-code',
  parentId: 'folder',
  modifiedAt: 42,
);

class Collector extends ChangeNotifier implements OfflineDownloads {
  final selected = <MusicTrack>[];
  @override
  Future<void> enqueue(MusicTrack track) async => selected.add(track);
  @override
  Future<OfflineEnqueueBatchResult> enqueueBatch(
    Iterable<MusicTrack> tracks,
  ) async {
    selected.addAll(tracks);
    return OfflineEnqueueBatchResult(
      accepted: selected.length,
      skipped: 0,
      failed: 0,
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('single and batch commands strip only user tag projection', () async {
    final downloads = Collector();
    addTearDown(downloads.dispose);
    final commands = AppDownloadCommands(
      downloads: downloads,
      sourceTrack: (_) => raw,
    );
    final displayed = TrackMetadataOverride(
      sha1: raw.sha1,
      byteSize: raw.fileSize,
      title: 'User title',
      artist: 'User artist',
    ).apply(raw);
    await commands.enqueue(displayed);
    await commands.enqueueBatch([displayed, displayed]);
    expect(downloads.selected, [raw, raw, raw]);
    expect(displayed.title, 'User title');
  });

  test(
    'matching current source tags win over the older projection provenance',
    () async {
      final downloads = Collector();
      addTearDown(downloads.dispose);
      final displayed = TrackMetadataOverride(
        sha1: raw.sha1,
        byteSize: raw.fileSize,
        title: 'User title',
      ).apply(raw);
      final refreshed = raw.copyWith(
        title: 'Fresh file tag',
        genre: 'Fresh genre',
      );
      // Even an accidentally decorated catalog callback must expose raw tags.
      final catalog = TrackMetadataOverride(
        sha1: raw.sha1,
        byteSize: raw.fileSize,
        title: 'Other display title',
      ).apply(refreshed);
      final commands = AppDownloadCommands(
        downloads: downloads,
        sourceTrack: (choice) {
          expect(identical(choice, displayed), isTrue);
          return catalog;
        },
      );
      await commands.enqueue(displayed);
      expect(identical(downloads.selected.single, refreshed), isTrue);
      expect(downloads.selected.single.title, 'Fresh file tag');
      expect(downloads.selected.single.genre, 'Fresh genre');
    },
  );

  test(
    'a projection retains its original source without a live catalog callback',
    () async {
      final downloads = Collector();
      addTearDown(downloads.dispose);
      final commands = AppDownloadCommands(downloads: downloads);
      final displayed = TrackMetadataOverride(
        sha1: raw.sha1,
        byteSize: raw.fileSize,
        title: 'User title',
      ).apply(raw);
      await commands.enqueueBatch([displayed]);
      expect(identical(downloads.selected.single, raw), isTrue);
    },
  );

  test('normalization never redirects a stale selection to different bytes or source', () async {
    final downloads = Collector();
    addTearDown(downloads.dispose);
    var current = raw;
    final commands = AppDownloadCommands(
      downloads: downloads,
      sourceTrack: (_) => current,
    );
    final displayed = TrackMetadataOverride(
      sha1: raw.sha1,
      byteSize: raw.fileSize,
      title: 'User title',
    ).apply(raw);
    final changes = [
      raw.copyWith(id: '115:other'),
      raw.copyWith(sourceId: 'other'),
      raw.copyWith(sourceType: MusicSourceType.offline),
      raw.copyWith(filePath: '/replacement'),
      raw.copyWith(sha1: 'b' * 40),
      raw.copyWith(fileSize: 124),
      raw.copyWith(modifiedAt: 43),
      raw.copyWith(fileModifiedMicros: 1),
      raw.copyWith(pickCode: 'replacement'),
      raw.copyWith(parentId: 'replacement'),
      raw.copyWith(fileName: 'replacement.flac'),
      raw.copyWith(extension: 'mp3'),
      raw.copyWith(isTemporary: true),
    ];
    for (final changed in changes) {
      current = changed;
      await commands.enqueue(displayed);
      expect(identical(downloads.selected.last, raw), isTrue);
      expect(downloads.selected.last.sha1, raw.sha1);
      expect(downloads.selected.last.pickCode, raw.pickCode);
    }
  });

  for (final state in ['deleted', 'replaced']) {
    for (final batch in [false, true]) {
      test(
        '$state current source retains selected original labels for ${batch ? 'batch' : 'single'} download',
        () async {
          final downloads = Collector();
          addTearDown(downloads.dispose);
          MusicTrack? current = raw;
          final commands = AppDownloadCommands(
            downloads: downloads,
            sourceTrack: (_) => current,
          );
          final displayed = TrackMetadataOverride(
            sha1: raw.sha1,
            byteSize: raw.fileSize,
            title: 'User title',
            artist: '',
          ).apply(raw);
          current = state == 'deleted'
              ? null
              : raw.copyWith(
                  sha1: 'b' * 40,
                  fileSize: raw.fileSize + 1,
                  title: 'Replacement file title',
                  modifiedAt: 43,
                );
          if (batch) {
            await commands.enqueueBatch([displayed, displayed]);
          } else {
            await commands.enqueue(displayed);
          }
          expect(downloads.selected, hasLength(batch ? 2 : 1));
          for (final selected in downloads.selected) {
            expect(identical(selected, raw), isTrue);
            expect(selected.title, 'File title');
            expect(selected.artist, 'File artist');
            expect(selected.sha1, raw.sha1);
            expect(selected.fileSize, raw.fileSize);
            expect(selected.modifiedAt, raw.modifiedAt);
          }
          expect(displayed.title, 'User title');
        },
      );
    }
  }

  for (final stale in [false, true]) {
    test(
      'production facade keeps manifest and verified offline source tags raw ${stale ? 'after replacement and deletion' : 'with current sources'}',
      () async {
        final directory = await Directory.systemTemp.createTemp(
          'metadata-download-',
        );
        addTearDown(() => directory.delete(recursive: true));
        final database = await MusicDatabase.openInMemory();
        addTearDown(database.close);
        SharedPreferences.setMockInitialValues({});
        final preferences = await AppPreferences.load();
        final firstBytes = List<int>.generate(4096, (i) => i % 251);
        final secondBytes = List<int>.generate(4096, (i) => (i + 1) % 251);
        final first = raw.copyWith(
          fileSize: firstBytes.length,
          sha1: sha1.convert(firstBytes).toString(),
        );
        final second = raw.copyWith(
          id: '115:second',
          sourceId: 'second',
          title: 'Second file title',
          fileSize: secondBytes.length,
          sha1: sha1.convert(secondBytes).toString(),
        );
        await database.upsertTracks([first, second]);
        final manager = OfflineDownloadManager(
          directory: Directory('${directory.path}/downloads'),
          accountId: () => 'test-account',
          sessionEpoch: () => 1,
          resolveSource: (track, _) async => PlaybackSource(
            trackId: track.id,
            uri: Uri.https(
              'download.invalid',
              track.id == first.id ? '/first' : '/second',
            ),
          ),
          clientFactory: () => MockClient(
            (request) async => http.Response.bytes(
              request.url.path == '/first' ? firstBytes : secondBytes,
              200,
            ),
          ),
          onCompletedTracksChanged: (tracks) =>
              database.syncTracksForSource(MusicSourceType.offline, tracks),
          requireCatalogSync: true,
        );
        await manager.initialize();
        final deps = AppDependencies.createInMemory(
          database: database,
          preferences: preferences,
          offlineDownloads: manager,
        );
        addTearDown(deps.dispose);
        await deps.libraryController.initialize();
        final firstOverride = TrackMetadataOverride(
          sha1: first.sha1,
          byteSize: first.fileSize,
          title: 'User first label',
        );
        final secondOverride = TrackMetadataOverride(
          sha1: second.sha1,
          byteSize: second.fileSize,
          title: 'User second label',
        );
        await deps.libraryController.saveMetadataOverride(
          first,
          null,
          firstOverride,
        );
        await deps.libraryController.saveMetadataOverride(
          second,
          null,
          secondOverride,
        );
        final selectedFirst = deps.libraryController.effectiveTrack(first);
        final selectedSecond = deps.libraryController.effectiveTrack(second);
        if (stale) {
          await database.upsertTracks([
            first.copyWith(
              sha1: 'b' * 40,
              fileSize: first.fileSize + 1,
              modifiedAt: first.modifiedAt + 1,
              title: 'Replacement file title',
            ),
          ]);
          await deps.libraryController.reloadCatalog(
            minimumRevision: await database.getCatalogRevision(),
          );
        }
        await deps.offlineDownloads!.enqueue(selectedFirst);
        await manager.waitForIdle();
        if (stale) {
          await database.deleteTracksBySource(MusicSourceType.cloud115);
          await deps.libraryController.reloadCatalog(
            minimumRevision: await database.getCatalogRevision(),
          );
        }
        final batch = await deps.offlineDownloads!.enqueueBatch([
          selectedSecond,
        ]);
        expect(batch.accepted, 1);
        await manager.waitForIdle();
        expect(manager.entries.map((entry) => entry.track.title).toSet(), {
          'File title',
          'Second file title',
        });
        expect(manager.entries.every((entry) => entry.isComplete), isTrue);
        final manifest = jsonDecode(
          await File('${directory.path}/downloads/manifest.json')
              .readAsString(),
        ) as Map;
        final titles = (manifest['entries'] as List)
            .map((entry) => ((entry as Map)['track'] as Map)['title'])
            .toSet();
        expect(titles, {'File title', 'Second file title'});
        expect(
          (await database.getTracksBySource(MusicSourceType.offline))
              .map((track) => track.title)
              .toSet(),
          titles,
        );
        final snapshot = await database.getCatalogSnapshot();
        if (stale) {
          expect(snapshot.metadataOverrides, isEmpty);
        } else {
          expect(snapshot.metadataOverrides[first.id], firstOverride);
          expect(snapshot.metadataOverrides[second.id], secondOverride);
        }
      },
    );
  }
}
