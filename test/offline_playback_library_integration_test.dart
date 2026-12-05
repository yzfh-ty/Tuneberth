import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tuneberth/app/app_dependencies.dart';
import 'package:tuneberth/core/auth/auth_session.dart';
import 'package:tuneberth/core/auth/auth_tokens.dart';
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
import 'package:tuneberth/features/offline/data/offline_download_manager.dart';
import 'package:tuneberth/features/offline/domain/offline_download.dart';
import 'package:tuneberth/features/playback/domain/playback_engine.dart';
import 'package:tuneberth/features/playback/domain/playback_session_snapshot.dart';
import 'package:tuneberth/features/playback/domain/playback_source.dart';
import 'package:tuneberth/features/playback/presentation/playback_coordinator.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'same-account cloud playback uses verified file without resolving URL',
    () async {
      final fixture = await _Fixture.create();
      addTearDown(fixture.close);
      final copy = await fixture.download();
      await fixture.database.upsertTracks([fixture.cloudTrack]);
      final requests = fixture.urlRequests;

      await fixture.playback.playQueue([fixture.cloudTrack]);
      await _settle();

      expect(fixture.engine.loaded.single.uri, File(copy.filePath).uri);
      expect(fixture.engine.loaded.single.trackId, fixture.cloudTrack.id);
      expect(fixture.engine.loaded.single.headers, isEmpty);
      expect(fixture.urlRequests, requests);
      expect(fixture.fileRequests, 1);
    },
  );

  test('restored cloud selection plays its verified offline copy at saved position', () async {
    final fixture = await _Fixture.create();
    addTearDown(fixture.close);
    final copy = await fixture.download();
    await fixture.database.upsertTracks([fixture.cloudTrack]);
    await fixture.preferences.setPlaybackSession(
      PlaybackSessionSnapshot(
        queueIds: [fixture.cloudTrack.id],
        currentIndex: 0,
        position: const Duration(milliseconds: 6789),
      ),
    );
    final requests = fixture.urlRequests;

    await fixture.playback.restoreSession();
    expect(fixture.playback.status, PlaybackStatus.paused);
    expect(fixture.engine.loaded, isEmpty);
    await fixture.playback.play();
    await _settle();

    expect(fixture.playback.status, PlaybackStatus.playing);
    expect(fixture.engine.loaded.single.uri, File(copy.filePath).uri);
    expect(fixture.engine.positions.single.inMilliseconds, 6789);
    expect(fixture.urlRequests, requests);
    expect(fixture.fileRequests, 1);
  });

  test(
    'stop then play retains offline preference for the cloud queue item',
    () async {
      final fixture = await _Fixture.create();
      addTearDown(fixture.close);
      final copy = await fixture.download();
      await fixture.database.upsertTracks([fixture.cloudTrack]);
      await fixture.playback.playQueue([fixture.cloudTrack]);
      await _settle();
      final requests = fixture.urlRequests;

      await fixture.playback.stop();
      expect(fixture.playback.status, PlaybackStatus.idle);
      await fixture.playback.play();
      await _settle();

      expect(fixture.playback.status, PlaybackStatus.playing);
      expect(fixture.engine.loaded, hasLength(2));
      expect(fixture.engine.loaded.map((source) => source.uri), [
        File(copy.filePath).uri,
        File(copy.filePath).uri,
      ]);
      expect(fixture.urlRequests, requests);
      expect(fixture.fileRequests, 1);
    },
  );

  test('expired active cloud source forces fresh URL even if a copy finished meanwhile', () async {
    final fixture = await _Fixture.create();
    addTearDown(fixture.close);
    await fixture.database.upsertTracks([fixture.cloudTrack]);
    await fixture.playback.playQueue([fixture.cloudTrack]);
    await _settle();
    expect(fixture.engine.loaded.single.uri.scheme, 'https');
    // The open source is remote while a matching offline copy becomes available.
    await fixture.download();
    await fixture.playback.seek(const Duration(seconds: 16));
    await _settle();
    final requests = fixture.urlRequests;

    fixture.engine._emit(
      fixture.engine.current.copyWith(
        status: PlaybackStatus.error,
        errorMessage: 'HTTP 403',
      ),
    );
    await _eventually(
      () => fixture.engine.loaded.length == 2 && fixture.playback.isPlaying,
    );

    expect(fixture.engine.loaded.last.uri.scheme, 'https');
    expect(fixture.urlRequests, requests + 1);
    expect(fixture.engine.positions.last, const Duration(seconds: 16));
    expect(fixture.manager.completedTracks, hasLength(1));
    expect(fixture.fileRequests, 1);
    // A second failure is surfaced rather than creating an unbounded retry loop.
    fixture.engine._emit(
      fixture.engine.current.copyWith(
        status: PlaybackStatus.error,
        errorMessage: 'HTTP 403',
      ),
    );
    await _settle();
    expect(fixture.playback.status, PlaybackStatus.error);
    expect(fixture.engine.loaded, hasLength(2));
    expect(fixture.urlRequests, requests + 1);
    // Explicit retry from the surfaced error also bypasses the offline copy
    // and the refreshed in-memory URL cache.
    await fixture.playback.play();
    await _settle();
    expect(fixture.playback.status, PlaybackStatus.playing);
    expect(fixture.engine.loaded, hasLength(3));
    expect(fixture.engine.loaded.last.uri.scheme, 'https');
    expect(fixture.urlRequests, requests + 2);
  });

  test('failed cloud selection pauses previous audio and saves its precise history', () async {
    final fixture = await _Fixture.create();
    addTearDown(fixture.close);
    await fixture.download();
    final unavailable = fixture.cloudTrack.copyWith(
      id: '115:unavailable',
      sourceId: 'unavailable',
      pickCode: 'unavailable',
      title: 'Unavailable song',
    );
    fixture.rejectedPickCode = unavailable.pickCode;
    await fixture.database.upsertTracks([fixture.cloudTrack, unavailable]);
    await fixture.playback.playQueue([fixture.cloudTrack, unavailable]);
    await _settle();
    await fixture.playback.seek(const Duration(milliseconds: 12567));
    await _settle();

    await fixture.playback.playQueueIndex(1);
    await _settle();
    await fixture.playback.flushSession();

    expect(fixture.playback.currentTrack?.id, unavailable.id);
    expect(fixture.playback.status, PlaybackStatus.error);
    expect(fixture.engine.current.trackId, fixture.cloudTrack.id);
    expect(fixture.engine.current.status, PlaybackStatus.paused);
    expect(fixture.engine.loaded, hasLength(1));
    expect(
      await fixture.database.getLastPositionMs(fixture.cloudTrack.id),
      12567,
    );
    expect((await fixture.database.getRecentHistory()).single.playCount, 1);
  });

  test(
    'a delayed old-source pause cannot silence a later queue selection',
    () async {
      final fixture = await _Fixture.create();
      addTearDown(fixture.close);
      final copy = await fixture.download();
      final unavailable = fixture.cloudTrack.copyWith(
        id: '115:unavailable',
        sourceId: 'unavailable',
        pickCode: 'unavailable',
        title: 'Superseded request',
      );
      fixture.rejectedPickCode = unavailable.pickCode;
      await fixture.database.upsertTracks([fixture.cloudTrack, unavailable]);
      await fixture.playback.playQueue([
        fixture.cloudTrack,
        unavailable,
        copy.localTrack,
      ]);
      await _settle();
      final gate = Completer<void>();
      final started = Completer<void>();
      fixture.engine.pauseGate = gate;
      fixture.engine.pauseStarted = started;
      addTearDown(() {
        if (!gate.isCompleted) gate.complete();
      });
      final requests = fixture.urlRequests;

      final old = fixture.playback.playQueueIndex(1);
      await started.future;
      final latest = fixture.playback.playQueueIndex(2);
      await _settle();
      expect(fixture.engine.loaded, hasLength(1));
      gate.complete();
      await Future.wait([old, latest]);
      await _settle();

      expect(fixture.playback.currentTrack?.id, copy.localTrack.id);
      expect(fixture.playback.status, PlaybackStatus.playing);
      expect(fixture.engine.current.trackId, copy.localTrack.id);
      expect(fixture.engine.current.status, PlaybackStatus.playing);
      expect(fixture.engine.loaded, hasLength(2));
      expect(
        fixture.urlRequests,
        requests,
        reason: 'superseded request must not resolve',
      );
    },
  );

  test(
    'another account cannot reuse a cloud identity cached by the first',
    () async {
      final fixture = await _Fixture.create();
      addTearDown(fixture.close);
      await fixture.download();
      await fixture.session.signInWithTokens(
        accessToken: 'account-b',
        refreshToken: '',
      );
      await fixture.database.upsertTracks([fixture.cloudTrack]);
      final requests = fixture.urlRequests;

      await fixture.playback.playQueue([fixture.cloudTrack]);
      await _settle();

      expect(fixture.engine.loaded.single.uri.scheme, 'https');
      expect(fixture.urlRequests, requests + 1);
      expect(fixture.engine.loaded.single.uri.path, '/account-b/audio');
    },
  );

  test(
    'device-owned offline copy remains playable after logout without network',
    () async {
      final fixture = await _Fixture.create();
      addTearDown(fixture.close);
      final copy = await fixture.download();
      await fixture.session.disconnect();
      final requests = fixture.urlRequests;

      await fixture.playback.playQueue([copy.localTrack]);
      await _settle();

      expect(fixture.engine.loaded.single.uri, File(copy.filePath).uri);
      expect(fixture.playback.status, PlaybackStatus.playing);
      expect(fixture.urlRequests, requests);
      expect(fixture.fileRequests, 1);
    },
  );

  for (final corrupt in [false, true]) {
    test(
      'offline ${corrupt ? 'hash mismatch' : 'missing file'} rejects playback and preserves relations through repair',
      () async {
        final fixture = await _Fixture.create();
        addTearDown(fixture.close);
        final copy = await fixture.download();
        final track = copy.localTrack;
        await fixture.library.toggleFavorite(track.id);
        final playlist = (await fixture.library.createPlaylist('Repairable'))!;
        await fixture.library.addTrackToPlaylist(playlist, track.id);
        await fixture.repository.recordPlayback(
          track.id,
          positionMs: 6789,
          incrementPlayCount: true,
        );
        if (corrupt) {
          await File(copy.filePath)
              .writeAsBytes(List.filled(fixture.bytes.length, 99), flush: true);
        } else {
          await File(copy.filePath).delete();
        }
        final requests = fixture.urlRequests;

        await fixture.playback.playQueue([track]);
        await _settle();

        expect(fixture.playback.status, PlaybackStatus.error);
        expect(fixture.playback.errorMessage, contains('离线文件'));
        expect(fixture.engine.loaded, isEmpty);
        expect(fixture.urlRequests, requests);
        expect(fixture.fileRequests, 1);
        expect(
          fixture.manager.entries.single.status,
          OfflineDownloadStatus.failed,
        );
        expect(fixture.manager.completedTracks, isEmpty);
        expect(
          (await fixture.database.getTrackById(track.id))?.isOffline,
          isTrue,
        );
        expect(await fixture.database.getFavoriteIds(), {track.id});
        expect((await fixture.database.getPlaylists()).single.trackIds, [
          track.id,
        ]);
        var history = (await fixture.database.getRecentHistory()).single;
        expect(history.trackId, track.id);
        expect(history.playCount, 1);
        expect(history.lastPositionMs, 6789);

        await fixture.manager.retry(copy.id);
        await fixture.manager.waitForIdle();

        expect(
          fixture.manager.entries.single.status,
          OfflineDownloadStatus.completed,
        );
        expect(fixture.manager.completedTracks.single.id, track.id);
        expect(fixture.library.favoriteIds, {track.id});
        expect(fixture.library.playlists.single.trackIds, [track.id]);
        history = (await fixture.database.getRecentHistory()).single;
        expect(
          history.playCount,
          1,
          reason: 'repair must preserve play counts',
        );
        expect(history.lastPositionMs, 6789);
        expect(await File(copy.filePath).readAsBytes(), fixture.bytes);
        expect(fixture.fileRequests, 2);
        final repairedRequests = fixture.urlRequests;

        await fixture.playback.playQueue([track], resumeLastPosition: true);
        await _settle();
        await fixture.playback.flushSession();

        expect(fixture.playback.status, PlaybackStatus.playing);
        expect(fixture.engine.loaded.single.uri, File(copy.filePath).uri);
        expect(fixture.engine.positions.single.inMilliseconds, 6789);
        expect(fixture.urlRequests, repairedRequests);
        expect(fixture.fileRequests, 2);
        expect((await fixture.database.getRecentHistory()).single.playCount, 2);
      },
    );
  }

  test('completed catalog supports favorites, playlists, history and paused restoration', () async {
    final fixture = await _Fixture.create();
    addTearDown(fixture.close);
    final copy = await fixture.download();
    final track = copy.localTrack;
    expect(fixture.library.rawTracks.single.id, track.id);
    expect((await fixture.database.getTrackById(track.id))?.isOffline, isTrue);
    await fixture.library.toggleFavorite(track.id);
    final playlistId = (await fixture.library.createPlaylist('离线收藏'))!;
    await fixture.library.addTrackToPlaylist(playlistId, track.id);
    await fixture.playback.playQueue([track]);
    await _settle();
    await fixture.playback.seek(const Duration(milliseconds: 12345));
    await _settle();
    await fixture.playback.flushSession();
    await fixture.playback.close();

    final engine = _Engine();
    final restored = PlaybackCoordinator(
      engine: engine,
      cloudGateway: fixture.gateway,
      repository: fixture.repository,
      preferences: fixture.preferences,
      offlineDownloads: fixture.manager,
    );
    addTearDown(() async {
      await restored.close();
      await engine.dispose();
    });
    final requests = fixture.urlRequests;
    await restored.restoreSession();

    expect(restored.status, PlaybackStatus.paused);
    expect(restored.currentTrack?.id, track.id);
    expect(restored.position.inMilliseconds, 12345);
    expect(engine.loaded, isEmpty, reason: 'restore must not open or autoplay');
    expect(fixture.urlRequests, requests);
    expect(await fixture.database.getFavoriteIds(), {track.id});
    expect((await fixture.database.getPlaylists()).single.trackIds, [track.id]);
    final history = (await restored.recentHistory()).single;
    expect(history.track.id, track.id);
    expect(history.entry.playCount, 1);
    expect(history.entry.lastPositionMs, 12345);
    await restored.play();
    await _settle();
    expect(engine.loaded.single.uri, File(copy.filePath).uri);
    expect(engine.positions.single.inMilliseconds, 12345);
    expect(fixture.urlRequests, requests);
  });

  test('local/cloud clearing preserves offline row and associations', () async {
    final fixture = await _Fixture.create();
    addTearDown(fixture.close);
    final track = (await fixture.download()).localTrack;
    await fixture.database.upsertTracks([
      fixture.cloudTrack,
      const MusicTrack(
        id: 'local:original',
        sourceId: 'original',
        sourceType: MusicSourceType.local,
        title: 'Local original',
      ),
    ]);
    await fixture.library.toggleFavorite(track.id);
    final playlist = (await fixture.library.createPlaylist('Offline'))!;
    await fixture.library.addTrackToPlaylist(playlist, track.id);
    await fixture.repository.recordPlayback(
      track.id,
      positionMs: 999,
      incrementPlayCount: true,
    );

    await fixture.repository.syncLocalFolders([]);
    await fixture.repository.clearCloudTracks();

    expect((await fixture.database.getAllTracks()).single.id, track.id);
    expect(await fixture.database.getFavoriteIds(), {track.id});
    expect((await fixture.database.getPlaylists()).single.trackIds, [track.id]);
    expect(
      (await fixture.database.getRecentHistory()).single.trackId,
      track.id,
    );
    expect(await fixture.database.getLastPositionMs(track.id), 999);
    expect(await File(track.filePath).exists(), isTrue);
  });

  test(
    'removing completed copy reconciles catalog and dependent relations',
    () async {
      final fixture = await _Fixture.create();
      addTearDown(fixture.close);
      final copy = await fixture.download();
      final track = copy.localTrack;
      await fixture.library.toggleFavorite(track.id);
      final playlist = (await fixture.library.createPlaylist('Offline'))!;
      await fixture.library.addTrackToPlaylist(playlist, track.id);
      await fixture.repository.recordPlayback(track.id, positionMs: 123);

      await fixture.manager.remove(copy.id);

      expect(await File(copy.filePath).exists(), isFalse);
      expect(fixture.manager.entries, isEmpty);
      expect(fixture.library.rawTracks, isEmpty);
      expect(fixture.library.favoriteIds, isEmpty);
      expect(fixture.library.playlists.single.trackIds, isEmpty);
      expect(await fixture.database.getTrackById(track.id), isNull);
      expect(await fixture.database.getFavoriteIds(), isEmpty);
      expect((await fixture.database.getPlaylists()).single.trackIds, isEmpty);
      expect(await fixture.database.getRecentHistory(), isEmpty);
    },
  );

  test(
    'AppDependencies logout cancels pending transfer and prevents publication',
    () async {
      final fixture = await _Fixture.create();
      addTearDown(fixture.close);
      final response = Completer<http.StreamedResponse>();
      final started = Completer<void>();
      fixture.blockTransfer = () {
        started.complete();
        return response.future;
      };
      await fixture.manager.enqueue(fixture.cloudTrack);
      await started.future;

      await fixture.session.disconnect();
      // The request is still blocked: account-listener cancellation must wake
      // the worker immediately, rather than merely noticing the next response
      // or the manager's 30-second network timeout.
      await fixture.manager.waitForIdle().timeout(const Duration(seconds: 2));
      expect(response.isCompleted, isFalse);
      response.complete(
        http.StreamedResponse(Stream.value(fixture.bytes), 200),
      );
      await _settle();

      expect(
        fixture.manager.entries.single.status,
        OfflineDownloadStatus.cancelled,
      );
      expect(fixture.manager.completedTracks, isEmpty);
      expect(await fixture.database.getAllTracks(), isEmpty);
      final files = await Directory(p.join(fixture.directory.path, 'audio'))
          .list()
          .where(
            (entity) =>
                entity.path.endsWith('.part') || entity.path.endsWith('.mp3'),
          )
          .toList();
      expect(files, isEmpty);
    },
  );
}

Future<void> _settle() => Future<void>.delayed(Duration.zero);

Future<void> _eventually(bool Function() condition) async {
  final timeout = Stopwatch()..start();
  while (!condition()) {
    if (timeout.elapsed > const Duration(seconds: 2)) {
      fail('Playback operation did not settle');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

class _Fixture {
  _Fixture(this.directory);

  final Directory directory;
  final bytes = List<int>.generate(1024, (index) => index % 251);
  late final MusicTrack cloudTrack;
  late final MusicDatabase database;
  late final AppPreferences preferences;
  late final http.Client apiHttp;
  late final Open115Client client;
  late final AuthSession session;
  late final Open115Gateway gateway;
  late final TuneberthLibraryRepository repository;
  late final LibraryController library;
  late final OfflineDownloadManager manager;
  late final PlaybackCoordinator playback;
  late final AppDependencies dependencies;
  final engine = _Engine();
  int urlRequests = 0;
  int fileRequests = 0;
  String? rejectedPickCode;
  Future<http.StreamedResponse> Function()? blockTransfer;

  static Future<_Fixture> create() async {
    final fixture = _Fixture(
      await Directory.systemTemp.createTemp('offline-integration-'),
    );
    await fixture._initialize();
    return fixture;
  }

  Future<void> _initialize() async {
    SharedPreferences.setMockInitialValues({});
    preferences = await AppPreferences.load();
    database = await MusicDatabase.openInMemory();
    cloudTrack = MusicTrack(
      id: '115:audio',
      sourceId: 'audio',
      sourceType: MusicSourceType.cloud115,
      title: 'Downloaded song',
      artist: 'Artist',
      album: 'Album',
      duration: const Duration(minutes: 3),
      fileName: 'audio.mp3',
      extension: 'mp3',
      pickCode: 'pick',
      fileSize: bytes.length,
      sha1: sha1.convert(bytes).toString(),
      modifiedAt: 123,
    );
    apiHttp = MockClient((request) async {
      final account = request.headers['Authorization'] == 'Bearer account-b'
          ? 'account-b'
          : 'account-a';
      if (request.url.path == '/open/user/info') {
        return _json({'user_id': account, 'user_name': account});
      }
      if (request.url.path == '/open/ufile/downurl') {
        urlRequests++;
        if (request.bodyFields['pick_code'] == rejectedPickCode) {
          return http.Response('Unavailable source', 503);
        }
        return _json({
          'audio': {
            'file_name': 'audio.mp3',
            'file_size': bytes.length,
            'pick_code': 'pick',
            'url': {'url': 'https://example.invalid/$account/audio'},
          },
        });
      }
      throw StateError('Unexpected API request: ${request.url.path}');
    });
    client = Open115Client(
      httpClient: apiHttp,
      minRequestInterval: Duration.zero,
    );
    session = AuthSession(
      tokenStore: InMemoryTokenStore(
        const AuthTokens(accessToken: 'account-a', refreshToken: ''),
      ),
      client: client,
    );
    await session.restore();
    gateway = Open115Gateway(authSession: session, client: client);
    repository = TuneberthLibraryRepository(
      database: database,
      cloudGateway: gateway,
      localScanner: LocalLibraryScanner(metadataReader: LocalMetadataReader()),
    );
    library = LibraryController(
      authSession: session,
      repository: repository,
      preferences: preferences,
    );
    manager = OfflineDownloadManager(
      directory: Directory(p.join(directory.path, 'audio')),
      accountId: () => session.isConnected ? session.user?.userId : null,
      sessionEpoch: () => session.sessionEpoch,
      resolveSource: (track, refresh) => gateway.resolvePlayback(
        track.id,
        pickCode: track.pickCode,
        forceRefresh: refresh,
      ),
      clientFactory: () => MockClient.streaming((request, body) async {
        fileRequests++;
        final blocked = blockTransfer;
        if (blocked != null) return blocked();
        return http.StreamedResponse(
          Stream.fromIterable([bytes.sublist(0, 512), bytes.sublist(512)]),
          200,
          contentLength: bytes.length,
          headers: {'content-type': 'audio/mpeg'},
        );
      }),
      onCompletedTracksChanged: library.syncOfflineTracks,
    );
    playback = PlaybackCoordinator(
      engine: engine,
      cloudGateway: gateway,
      repository: repository,
      preferences: preferences,
      offlineDownloads: manager,
    );
    dependencies = AppDependencies(
      preferences: preferences,
      database: database,
      open115Client: client,
      authSession: session,
      open115Gateway: gateway,
      libraryRepository: repository,
      libraryController: library,
      playbackEngine: engine,
      playbackCoordinator: playback,
      offlineDownloads: manager,
    );
    await manager.initialize();
  }

  Future<OfflineDownload> download() async {
    await manager.enqueue(cloudTrack);
    await manager.waitForIdle();
    final copy = manager.entries.single;
    expect(
      copy.status,
      OfflineDownloadStatus.completed,
      reason: copy.errorMessage,
    );
    return copy;
  }

  Future<void> close() async {
    await dependencies.dispose();
    apiHttp.close();
    await directory.delete(recursive: true);
  }
}

http.Response _json(Map<String, Object> data) =>
    http.Response(jsonEncode({'state': true, 'code': 0, 'data': data}), 200);

class _Engine implements PlaybackEngine {
  final _states = StreamController<PlaybackState>.broadcast();
  final loaded = <PlaybackSource>[];
  final positions = <Duration>[];
  PlaybackState current = const PlaybackState(status: PlaybackStatus.idle);
  Completer<void>? pauseStarted;
  Completer<void>? pauseGate;

  void _emit(PlaybackState state) {
    current = state;
    _states.add(state);
  }

  @override
  Stream<PlaybackState> get states => _states.stream;
  @override
  Future<void> load(
    PlaybackSource source, {
    Duration position = Duration.zero,
  }) async {
    loaded.add(source);
    positions.add(position);
    _emit(
      PlaybackState(
        status: PlaybackStatus.paused,
        trackId: source.trackId,
        position: position,
        duration: const Duration(minutes: 3),
      ),
    );
  }

  @override
  Future<void> play() async =>
      _emit(current.copyWith(status: PlaybackStatus.playing));
  @override
  Future<void> pause() async {
    final started = pauseStarted;
    if (started != null && !started.isCompleted) started.complete();
    await pauseGate?.future;
    _emit(current.copyWith(status: PlaybackStatus.paused));
  }

  @override
  Future<void> seek(Duration position) async =>
      _emit(current.copyWith(position: position));
  @override
  Future<void> stop() async =>
      _emit(const PlaybackState(status: PlaybackStatus.idle));
  @override
  Future<void> setVolume(double volume) async {}
  @override
  Future<void> setMuted(bool muted) async {}
  @override
  Future<List<AudioOutputDeviceInfo>> listAudioDevices() async => [];
  @override
  Future<void> setAudioDevice(String deviceId) async {}
  @override
  Future<void> dispose() => _states.close();
}
