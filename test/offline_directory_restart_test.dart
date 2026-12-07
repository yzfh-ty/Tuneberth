import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tuneberth/app/app_dependencies.dart';
import 'package:tuneberth/core/auth/auth_session.dart';
import 'package:tuneberth/core/auth/token_store.dart';
import 'package:tuneberth/core/network/open115_client.dart';
import 'package:tuneberth/core/network/open115_gateway.dart';
import 'package:tuneberth/core/storage/app_preferences.dart';
import 'package:tuneberth/core/storage/music_database.dart';
import 'package:tuneberth/features/library/data/local_library_scanner.dart';
import 'package:tuneberth/features/library/data/local_metadata_reader.dart';
import 'package:tuneberth/features/library/data/tuneberth_library_repository.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/library/presentation/library_controller.dart';
import 'package:tuneberth/features/offline/data/offline_directory_coordinator.dart';
import 'package:tuneberth/features/offline/data/offline_download_manager.dart';
import 'package:tuneberth/features/offline/presentation/offline_directory_controller.dart';
import 'package:tuneberth/features/playback/data/media_kit_playback_engine.dart';
import 'package:tuneberth/features/playback/domain/playback_engine.dart';
import 'package:tuneberth/features/playback/domain/playback_session_snapshot.dart';
import 'package:tuneberth/features/playback/domain/playback_source.dart';
import 'package:tuneberth/features/playback/presentation/playback_coordinator.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('restart migration preserves database relations and restores paused queue at new path', () async {
    final fixture = await _Fixture.create();
    addTearDown(fixture.close);
    final first = await fixture.start();
    await first.enqueue(fixture.cloud);
    await first.waitForIdle();
    final copy = first.completedTracks.single;
    await fixture.database.setFavorite(copy.id, true);
    final playlist = await fixture.database.createPlaylistWithTracks('随身听', [
      copy.id,
    ]);
    await fixture.database.recordPlayback(
      copy.id,
      positionMs: 12345,
      incrementPlayCount: true,
    );
    await fixture.preferences.setPlaybackSession(
      PlaybackSessionSnapshot(
        queueIds: [copy.id],
        currentIndex: 0,
        position: const Duration(milliseconds: 12345),
      ),
    );
    await fixture.controller!.selectParentDirectory(
      p.join(fixture.root.path, 'external'),
    );
    final target = fixture.controller!.pendingPlan!.targetPath;
    expect(first.completedTracks.single.filePath, copy.filePath);
    final requests = fixture.requests;
    await fixture.stop();

    final second = await fixture.start();
    expect(second.completedTracks.single.id, copy.id);
    final relocated = second.completedTracks.single;
    expect(p.dirname(relocated.filePath), target);
    expect(await File(relocated.filePath).readAsBytes(), fixture.bytes);
    expect(await File(copy.filePath).readAsBytes(), fixture.bytes);
    expect(await fixture.database.getFavoriteIds(), {copy.id});
    expect((await fixture.database.getPlaylists()).single.id, playlist);
    expect((await fixture.database.getPlaylists()).single.trackIds, [copy.id]);
    expect((await fixture.database.getRecentHistory()).single.playCount, 1);
    expect(
      (await fixture.database.getRecentHistory()).single.lastPositionMs,
      12345,
    );
    expect(
      fixture.controller!.retainedSourcePaths,
      contains(p.dirname(copy.filePath)),
    );

    final engine = _RecordingEngine();
    final client = Open115Client();
    final account = AuthSession(
      tokenStore: InMemoryTokenStore(),
      client: client,
      appId: fixture.preferences.open115AppId,
    );
    final gateway = Open115Gateway(authSession: account, client: client);
    final repository = TuneberthLibraryRepository(
      database: fixture.database,
      cloudGateway: gateway,
      localScanner: LocalLibraryScanner(metadataReader: LocalMetadataReader()),
    );
    final library = LibraryController(
      authSession: account,
      repository: repository,
      preferences: fixture.preferences,
    );
    final playback = PlaybackCoordinator(
      engine: engine,
      cloudGateway: gateway,
      repository: repository,
      preferences: fixture.preferences,
      offlineDownloads: second,
    );
    final deps = AppDependencies(
      open115Client: client,
      database: fixture.database,
      preferences: fixture.preferences,
      authSession: account,
      open115Gateway: gateway,
      libraryRepository: repository,
      libraryController: library,
      playbackEngine: engine,
      playbackCoordinator: playback,
      offlineDownloads: second,
    );
    // Dependency disposal belongs to this fixture; avoid closing its database
    // twice while still draining actual playback/library listeners.
    addTearDown(() async {
      await playback.close();
      await library.close();
      gateway.dispose();
      account.dispose();
      client.dispose();
      await engine.dispose();
    });
    await deps.playbackCoordinator.restoreSession();
    expect(deps.playbackCoordinator.status, PlaybackStatus.paused);
    expect(engine.loads, isEmpty);
    await deps.playbackCoordinator.play();
    expect(engine.loads.single.uri, File(relocated.filePath).uri);
    expect(engine.positions.single, const Duration(milliseconds: 12345));
    expect(fixture.requests, requests);
  });

  test('unmounted active directory preserves rows and does not recreate an empty store', () async {
    final fixture = await _Fixture.create();
    addTearDown(fixture.close);
    final first = await fixture.start();
    await first.enqueue(fixture.cloud);
    await first.waitForIdle();
    final copy = first.completedTracks.single;
    await fixture.database.setFavorite(copy.id, true);
    await fixture.controller!.selectParentDirectory(
      p.join(fixture.root.path, 'external'),
    );
    await fixture.stop();
    final second = await fixture.start();
    final active = p.dirname(second.completedTracks.single.filePath);
    await fixture.stop();
    final moved = await Directory(active).rename('$active-unmounted');
    await expectLater(fixture.start(), throwsA(anything));
    expect(await Directory(active).exists(), isFalse);
    expect(
      (await fixture.database.getTracksBySource(MusicSourceType.offline))
          .single
          .id,
      copy.id,
    );
    expect(await fixture.database.getFavoriteIds(), {copy.id});
    expect(fixture.controller!.available, isFalse);
    expect(fixture.controller!.warning, contains('已保留'));
    await moved.rename(active);
  });

  test(
    'catalog commit failure rolls back paths and retains originals',
    () async {
      final fixture = await _Fixture.create();
      addTearDown(fixture.close);
      final first = await fixture.start();
      await first.enqueue(fixture.cloud);
      await first.waitForIdle();
      final copy = first.completedTracks.single;
      await fixture.database.setFavorite(copy.id, true);
      await fixture.controller!.selectParentDirectory(
        p.join(fixture.root.path, 'external'),
      );
      final target = fixture.controller!.pendingPlan!.targetPath;
      await fixture.stop();
      fixture.rejectCatalogRoot = target;
      final restored = await fixture.start();
      expect(restored.completedTracks.single.filePath, copy.filePath);
      expect(
        (await fixture.database.getAllTracks()).single.filePath,
        copy.filePath,
      );
      expect(await fixture.database.getFavoriteIds(), {copy.id});
      expect(await File(copy.filePath).readAsBytes(), fixture.bytes);
      expect(fixture.controller!.pendingPlan, isNotNull);
      expect(fixture.controller!.warning, isNotNull);
    },
  );
}

class _Fixture {
  _Fixture(this.root, this.database, this.preferences);
  final Directory root;
  final MusicDatabase database;
  final AppPreferences preferences;
  final bytes = List<int>.generate(4096, (i) => i % 251);
  OfflineDirectoryController? controller;
  OfflineDownloadManager? manager;
  int requests = 0;
  String? rejectCatalogRoot;

  MusicTrack get cloud => MusicTrack(
    id: '115:restart',
    sourceId: 'restart',
    sourceType: MusicSourceType.cloud115,
    title: '迁移后继续听',
    artist: '听泊',
    fileName: 'restart.flac',
    extension: 'flac',
    fileSize: bytes.length,
    sha1: sha1.convert(bytes).toString(),
    modifiedAt: 123,
    duration: const Duration(minutes: 3),
  );

  static Future<_Fixture> create() async {
    final root = await Directory.systemTemp.createTemp('tuneberth-restart-');
    return _Fixture(
      root,
      await MusicDatabase.open(customPath: p.join(root.path, 'library.db')),
      await AppPreferences.load(),
    );
  }

  Future<void> sync(List<MusicTrack> tracks) async {
    if (rejectCatalogRoot != null &&
        tracks.any(
          (t) => p.equals(p.dirname(t.filePath), rejectCatalogRoot!),
        )) {
      throw StateError('injected catalog failure');
    }
    await database.syncTracksForSource(MusicSourceType.offline, tracks);
  }

  Future<OfflineDownloadManager> start() async {
    final control = OfflineDirectoryController(
      preferences: preferences,
      coordinator: OfflineDirectoryCoordinator(
        supportDirectory: Directory(p.join(root.path, 'support')),
        defaultDirectory: Directory(
          p.join(root.path, 'support', 'offline_audio'),
        ),
      ),
      localLibraryRoots: () => [],
    );
    controller = control;
    manager = await control.openAtStartup<OfflineDownloadManager>(
      hasExistingOfflineTracks: (await database.getTracksBySource(
        MusicSourceType.offline,
      )).isNotEmpty,
      reconcileCatalog: sync,
      openManager: (directory, lease) async {
        final download = OfflineDownloadManager(
          directory: directory,
          directoryLease: lease,
          requireCatalogSync: true,
          accountId: () => 'account',
          sessionEpoch: () => 0,
          resolveSource: (track, _) async => PlaybackSource(
            trackId: track.id,
            uri: Uri.parse('https://audio.test/song'),
          ),
          clientFactory: () => MockClient((_) async {
            requests++;
            return http.Response.bytes(
              bytes,
              200,
              headers: {'content-type': 'audio/flac'},
            );
          }),
          onCompletedTracksChanged: sync,
        );
        try {
          await download.initialize();
          return download;
        } catch (_) {
          await download.close();
          rethrow;
        }
      },
    );
    return manager!;
  }

  Future<void> stop() async {
    await manager?.close();
    manager = null;
    await controller?.close();
    controller = null;
  }

  Future<void> close() async {
    await stop();
    await database.close();
    await root.delete(recursive: true);
  }
}

class _RecordingEngine extends NoopPlaybackEngine {
  final loads = <PlaybackSource>[];
  final positions = <Duration>[];
  @override
  Future<void> load(
    PlaybackSource source, {
    Duration position = Duration.zero,
  }) async {
    loads.add(source);
    positions.add(position);
    await super.load(source, position: position);
  }
}
