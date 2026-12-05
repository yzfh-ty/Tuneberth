import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tuneberth/app/app.dart';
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
import 'package:tuneberth/features/library/domain/library_merge.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/library/presentation/library_controller.dart';
import 'package:tuneberth/features/playback/domain/playback_engine.dart';
import 'package:tuneberth/features/playback/domain/playback_session_snapshot.dart';
import 'package:tuneberth/features/playback/domain/playback_source.dart';
import 'package:tuneberth/features/playback/domain/system_media_session.dart';
import 'package:tuneberth/features/playback/presentation/playback_coordinator.dart';

const _first = MusicTrack(
  id: '115:first',
  sourceId: 'first',
  sourceType: MusicSourceType.cloud115,
  title: 'First filename',
  fileName: 'first.flac',
  extension: 'flac',
  sha1: 'first-content',
  fileSize: 1024,
  modifiedAt: 1,
);
const _second = MusicTrack(
  id: '115:second',
  sourceId: 'second',
  sourceType: MusicSourceType.cloud115,
  title: 'Second filename',
  fileName: 'second.flac',
  extension: 'flac',
  sha1: 'second-content',
  fileSize: 2048,
  modifiedAt: 2,
  duration: Duration(minutes: 3),
);
const _queueOnly = MusicTrack(
  id: 'local:queue-only',
  sourceId: 'test',
  sourceType: MusicSourceType.local,
  title: 'Queue-only song',
  filePath: 'content://test.music/document/queue-only',
  duration: Duration(minutes: 3),
);

Future<void> _settle() => Future<void>.delayed(Duration.zero);

void main() {
  group('library metadata propagation', () {
    test('background enrichment updates queued tags, lyrics and media metadata without reopening audio', () async {
      final fixture = await _Fixture.create();
      addTearDown(fixture.close);
      final library = fixture.dependencies.libraryController;
      final playback = fixture.dependencies.playbackCoordinator;
      await playback.playQueue([_second, _first, _queueOnly], startIndex: 1);
      await _settle();
      fixture.engine.emit(
        fixture.engine.current.copyWith(
          position: const Duration(milliseconds: 12500),
        ),
      );
      await _settle();
      await playback.setLyricOffset(const Duration(milliseconds: 500));

      // Playback must consume raw revisions even when the visible library
      // deliberately excludes every cloud song.
      library.setSourceFilter(LibrarySourceFilter.local);
      library.setSearchQuery('no visible match');
      expect(library.tracks, isEmpty);
      final revision = library.tracksRevision;
      final loads = fixture.engine.loadedSources.length;
      final plays = fixture.engine.plays;
      final enrichedFirst = _first.copyWith(
        title: 'First embedded title',
        artist: 'Embedded artist',
        album: 'Embedded album',
        duration: const Duration(seconds: 210),
        lyrics: '[00:02.00]Opening line\n[00:12.00]Current line',
        coverPath: '/isolated/test-cover.png',
        metadataLoaded: true,
      );
      final enrichedSecond = _second.copyWith(
        title: 'Second embedded title',
        artist: 'Second artist',
        metadataLoaded: true,
      );
      fixture.gateway.updates = {
        _first.id: enrichedFirst,
        _second.id: enrichedSecond,
      };
      fixture.auth.connected = true;

      await library.enrichCloudMetadata();
      await _settle();

      expect(library.tracksRevision, revision + 2);
      expect(library.tracks, isEmpty);
      expect(playback.queue.map((track) => track.id), [
        _second.id,
        _first.id,
        _queueOnly.id,
      ]);
      expect(playback.queueIndex, 1);
      expect(playback.currentTrack?.title, enrichedFirst.title);
      expect(playback.currentTrack?.coverPath, enrichedFirst.coverPath);
      expect(playback.queue.first.title, enrichedSecond.title);
      expect(playback.queue.last, same(_queueOnly));
      expect(playback.position, const Duration(milliseconds: 12500));
      expect(playback.duration, const Duration(seconds: 210));
      expect(playback.lyricOffset, const Duration(milliseconds: 500));
      expect(
        playback.lyrics.lines[playback.activeLyricIndex].text,
        'Current line',
      );
      expect(playback.status, PlaybackStatus.playing);
      expect(fixture.engine.loadedSources, hasLength(loads));
      expect(fixture.engine.plays, plays);
      expect(fixture.gateway.resolutions, 1);
      expect(fixture.media.metadata?.title, enrichedFirst.title);
      expect(fixture.media.metadata?.coverPath, enrichedFirst.coverPath);
      expect(fixture.media.queues.last.index, 1);
      expect(fixture.media.queues.last.tracks.map((track) => track.title), [
        enrichedSecond.title,
        enrichedFirst.title,
        _queueOnly.title,
      ]);
      expect(
        (await fixture.database.getTrackById(_first.id))?.title,
        enrichedFirst.title,
      );
    });

    test(
      'enriched duration does not replace an actual engine timeline',
      () async {
        final fixture = await _Fixture.create();
        addTearDown(fixture.close);
        fixture.engine.reportedDuration = const Duration(minutes: 4);
        final playback = fixture.dependencies.playbackCoordinator;
        await playback.playQueue([_first]);
        await _settle();
        fixture.gateway.updates = {
          _first.id: _first.copyWith(
            duration: const Duration(seconds: 199),
            metadataLoaded: true,
          ),
        };
        fixture.auth.connected = true;

        await fixture.dependencies.libraryController.enrichCloudMetadata();
        await _settle();

        expect(playback.currentTrack?.duration, const Duration(seconds: 199));
        expect(playback.state.duration, const Duration(minutes: 4));
        expect(playback.duration, const Duration(minutes: 4));
        expect(fixture.engine.loadedSources, hasLength(1));
      },
    );

    test('search, favorites, playlists and unchanged enrichment do not republish the playback queue', () async {
      final fixture = await _Fixture.create();
      addTearDown(fixture.close);
      final library = fixture.dependencies.libraryController;
      final playback = fixture.dependencies.playbackCoordinator;
      await playback.playQueue([_first, _second]);
      await _settle();
      final revision = library.tracksRevision;
      final queuePublications = fixture.media.queues.length;
      var playbackNotifications = 0;
      playback.addListener(() => playbackNotifications++);

      library.setSearchQuery('First');
      library.setSourceFilter(LibrarySourceFilter.local);
      library.setSortOrder(LibrarySortOrder.recent);
      await library.toggleFavorite(_first.id);
      await library.createPlaylist('Saved songs');
      fixture.auth.connected = true;
      await library.enrichCloudMetadata();
      await _settle();

      expect(library.tracksRevision, revision);
      expect(library.isFavorite(_first.id), isTrue);
      expect(library.playlists.single.name, 'Saved songs');
      expect(fixture.gateway.enrichments, 2);
      expect(fixture.media.queues, hasLength(queuePublications));
      expect(playbackNotifications, 0);
      expect(playback.queue.map((track) => track.id), [_first.id, _second.id]);
      expect(fixture.engine.loadedSources, hasLength(1));
    });
  });

  group('precise playback flush', () {
    test('flush waits for the latest history write inside throttles without recounting playback', () async {
      final fixture = await _Fixture.create();
      addTearDown(fixture.close);
      final playback = fixture.dependencies.playbackCoordinator;
      await playback.playQueue([_second, _first]);
      await _settle();
      await playback.flushSession();
      fixture.engine.emit(
        fixture.engine.current.copyWith(
          position: const Duration(milliseconds: 12999),
        ),
      );
      await _settle();
      final gate = fixture.repository.blockNextHistoryWrite();
      var flushed = false;
      final flushing = playback.flushSession().then((_) => flushed = true);
      await gate.started.future;
      await _settle();
      expect(flushed, isFalse, reason: 'flush must await its history write');
      gate.release.complete();
      await flushing;

      expect(
        fixture.preferences.playbackSession?.position.inMilliseconds,
        12999,
      );
      expect(await fixture.database.getLastPositionMs(_second.id), 12999);
      expect((await fixture.database.getRecentHistory()).single.playCount, 1);
      fixture.engine.emit(
        fixture.engine.current.copyWith(
          position: const Duration(milliseconds: 13555),
        ),
      );
      await _settle();
      await playback.flushSession();
      await playback.flushSession();

      final history = (await fixture.database.getRecentHistory()).single;
      expect(history.lastPositionMs, 13555);
      expect(history.playCount, 1);
      expect(
        fixture.preferences.playbackSession?.position.inMilliseconds,
        13555,
      );
      expect(fixture.preferences.playbackSession?.queueIds, [
        _second.id,
        _first.id,
      ]);
      expect(playback.status, PlaybackStatus.playing);
      expect(fixture.engine.plays, 1);
      expect(fixture.engine.pauses, 0);
    });

    test(
      'flush of an unplayed restored selection preserves existing history',
      () async {
        final fixture = await _Fixture.create();
        addTearDown(fixture.close);
        await fixture.database.recordPlayback(
          _second.id,
          positionMs: 4200,
          incrementPlayCount: true,
        );
        await fixture.preferences.setPlaybackSession(
          PlaybackSessionSnapshot(
            queueIds: [_first.id, _second.id],
            currentIndex: 1,
            position: const Duration(seconds: 12),
          ),
        );
        final playback = fixture.dependencies.playbackCoordinator;
        await playback.restoreSession();
        await playback.seek(const Duration(milliseconds: 23456));

        await playback.flushSession();
        await playback.flushSession();

        expect(playback.status, PlaybackStatus.paused);
        expect(playback.currentTrack?.id, _second.id);
        expect(
          fixture.preferences.playbackSession?.position.inMilliseconds,
          23456,
        );
        final history = (await fixture.database.getRecentHistory()).single;
        expect(history.lastPositionMs, 4200);
        expect(history.playCount, 1);
        expect(fixture.engine.loadedSources, isEmpty);
        expect(fixture.engine.plays, 0);
        expect(fixture.gateway.resolutions, 0);
      },
    );
  });

  testWidgets(
    'application lifecycle flushes exact progress away from resumed without controlling playback',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1280, 800);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      SharedPreferences.setMockInitialValues({});
      final preferences = AppPreferences.fromSharedPreferences(
        await SharedPreferences.getInstance(),
      );
      final engine = _RecordingEngine();
      final dependencies = AppDependencies.createInMemory(
        preferences: preferences,
        playbackEngine: engine,
        open115Client: _blockedClient(),
      );
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await _pumpAction(tester, dependencies.dispose);
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });
      dependencies.libraryController.seedTracksForTesting([_queueOnly]);
      await tester.pumpWidget(TuneberthApp(dependencies: dependencies));
      final playback = dependencies.playbackCoordinator;
      await _pumpAction(tester, () => playback.playQueue([_queueOnly]));
      await _pumpAction(tester, playback.flushSession);

      engine.emit(
        engine.current.copyWith(position: const Duration(milliseconds: 10001)),
      );
      await tester.pump();
      expect(preferences.playbackSession?.position, Duration.zero);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await _pumpUntil(
        tester,
        () => preferences.playbackSession?.position.inMilliseconds == 10001,
      );

      engine.emit(
        engine.current.copyWith(position: const Duration(milliseconds: 11111)),
      );
      await tester.pump();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      expect(preferences.playbackSession?.position.inMilliseconds, 10001);

      var milliseconds = 12000;
      for (final state in [
        AppLifecycleState.inactive,
        AppLifecycleState.hidden,
        AppLifecycleState.paused,
        AppLifecycleState.detached,
      ]) {
        milliseconds += 111;
        engine.emit(
          engine.current.copyWith(
            position: Duration(milliseconds: milliseconds),
          ),
        );
        await tester.pump();
        tester.binding.handleAppLifecycleStateChanged(state);
        await _pumpUntil(
          tester,
          () =>
              preferences.playbackSession?.position.inMilliseconds ==
              milliseconds,
        );
      }

      expect(preferences.playbackSession?.queueIds, [_queueOnly.id]);
      expect(playback.status, PlaybackStatus.playing);
      expect(engine.loadedSources, hasLength(1));
      expect(engine.plays, 1);
      expect(engine.pauses, 0);
      expect(tester.takeException(), isNull);
    },
  );
}

Future<void> _pumpUntil(WidgetTester tester, bool Function() completed) async {
  for (var attempt = 0; attempt < 100 && !completed(); attempt++) {
    await tester.pump();
  }
  expect(
    completed(),
    isTrue,
    reason: 'asynchronous playback action did not finish',
  );
}

Future<void> _pumpAction(
  WidgetTester tester,
  Future<void> Function() action,
) async {
  var completed = false;
  Object? failure;
  StackTrace? stackTrace;
  unawaited(
    Future<void>.sync(action).then(
      (_) {
        completed = true;
      },
      onError: (Object error, StackTrace stack) {
        failure = error;
        stackTrace = stack;
        completed = true;
      },
    ),
  );
  await _pumpUntil(tester, () => completed);
  if (failure != null) Error.throwWithStackTrace(failure!, stackTrace!);
}

Open115Client _blockedClient() => Open115Client(
  httpClient: MockClient((_) async => http.Response('unexpected network', 500)),
);

class _Fixture {
  _Fixture(
    this.dependencies,
    this.preferences,
    this.database,
    this.auth,
    this.gateway,
    this.repository,
    this.engine,
    this.media,
  );

  final AppDependencies dependencies;
  final AppPreferences preferences;
  final MusicDatabase database;
  final _TestAuth auth;
  final _MetadataGateway gateway;
  final _HistoryGateRepository repository;
  final _RecordingEngine engine;
  final _RecordingMediaSession media;

  static Future<_Fixture> create() async {
    SharedPreferences.setMockInitialValues({});
    final preferences = AppPreferences.fromSharedPreferences(
      await SharedPreferences.getInstance(),
    );
    final database = await MusicDatabase.openInMemory();
    await database.upsertTracks([_first, _second]);
    final client = _blockedClient();
    final auth = _TestAuth(client);
    final gateway = _MetadataGateway(auth, client);
    final repository = _HistoryGateRepository(database, gateway);
    final library = LibraryController(
      authSession: auth,
      repository: repository,
      preferences: preferences,
    );
    final engine = _RecordingEngine();
    final media = _RecordingMediaSession();
    final playback = PlaybackCoordinator(
      engine: engine,
      cloudGateway: gateway,
      repository: repository,
      preferences: preferences,
      mediaSession: media,
    );
    final dependencies = AppDependencies(
      preferences: preferences,
      database: database,
      open115Client: client,
      authSession: auth,
      open115Gateway: gateway,
      libraryRepository: repository,
      libraryController: library,
      playbackEngine: engine,
      playbackCoordinator: playback,
    );
    await library.initialize();
    return _Fixture(
      dependencies,
      preferences,
      database,
      auth,
      gateway,
      repository,
      engine,
      media,
    );
  }

  Future<void> close() async {
    repository.releaseBlockedWrites();
    await dependencies.dispose();
  }
}

class _TestAuth extends AuthSession {
  _TestAuth(Open115Client client)
    : super(tokenStore: InMemoryTokenStore(), client: client);
  bool connected = false;
  @override
  bool get isConnected => connected;
}

class _MetadataGateway extends Open115Gateway {
  _MetadataGateway(AuthSession auth, Open115Client client)
    : super(authSession: auth, client: client);
  Map<String, MusicTrack> updates = {};
  int resolutions = 0;
  int enrichments = 0;

  @override
  Future<MusicTrack> enrichTrack(
    MusicTrack track, {
    bool Function()? isCancelled,
  }) async {
    enrichments++;
    return updates[track.id] ?? track;
  }

  @override
  Future<PlaybackSource> resolvePlayback(
    String trackId, {
    String? pickCode,
    bool forceRefresh = false,
  }) async {
    resolutions++;
    return PlaybackSource(
      trackId: trackId,
      uri: Uri.parse('https://audio.invalid/$trackId'),
    );
  }
}

class _HistoryGate {
  final started = Completer<void>();
  final release = Completer<void>();
}

class _HistoryGateRepository extends TuneberthLibraryRepository {
  _HistoryGateRepository(MusicDatabase database, Open115Gateway gateway)
    : super(
        database: database,
        cloudGateway: gateway,
        localScanner: LocalLibraryScanner(
          metadataReader: LocalMetadataReader(),
        ),
      );
  final _gates = <_HistoryGate>[];
  _HistoryGate? _next;

  _HistoryGate blockNextHistoryWrite() {
    final gate = _HistoryGate();
    _gates.add(gate);
    _next = gate;
    return gate;
  }

  void releaseBlockedWrites() {
    for (final gate in _gates) {
      if (!gate.release.isCompleted) gate.release.complete();
    }
  }

  @override
  Future<void> recordPlayback(
    String trackId, {
    int positionMs = 0,
    bool incrementPlayCount = false,
  }) async {
    final gate = _next;
    _next = null;
    if (gate != null) {
      gate.started.complete();
      await gate.release.future;
    }
    await super.recordPlayback(
      trackId,
      positionMs: positionMs,
      incrementPlayCount: incrementPlayCount,
    );
  }
}

class _RecordingEngine implements PlaybackEngine {
  final _states = StreamController<PlaybackState>.broadcast();
  final loadedSources = <PlaybackSource>[];
  PlaybackState current = const PlaybackState(status: PlaybackStatus.idle);
  Duration? reportedDuration;
  int plays = 0;
  int pauses = 0;

  void emit(PlaybackState state) {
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
    loadedSources.add(source);
    emit(
      PlaybackState(
        status: PlaybackStatus.paused,
        trackId: source.trackId,
        position: position,
        duration: reportedDuration,
      ),
    );
  }

  @override
  Future<void> play() async {
    plays++;
    emit(current.copyWith(status: PlaybackStatus.playing));
  }

  @override
  Future<void> pause() async {
    pauses++;
    emit(current.copyWith(status: PlaybackStatus.paused));
  }

  @override
  Future<void> seek(Duration position) async =>
      emit(current.copyWith(position: position));
  @override
  Future<void> stop() async =>
      emit(const PlaybackState(status: PlaybackStatus.idle));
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

class _RecordingMediaSession implements SystemMediaSession {
  final queues = <({List<MusicTrack> tracks, int index})>[];
  MusicTrack? metadata;

  @override
  void bindControls(SystemMediaControls controls) {}
  @override
  Future<void> updateMetadata(MusicTrack? track) async => metadata = track;
  @override
  Future<void> updateQueueMetadata(
    List<MusicTrack> tracks,
    int currentIndex,
  ) async {
    queues.add((tracks: List.of(tracks), index: currentIndex));
  }

  @override
  Future<void> updatePlaybackState(
    PlaybackState state, {
    bool canGoNext = false,
    bool canGoPrevious = false,
  }) async {}
  @override
  Future<void> dispose() async {}
}
