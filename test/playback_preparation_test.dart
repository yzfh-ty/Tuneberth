import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
// Observe actual platform writes, including setters accidentally used at init.
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:tuneberth/core/lifecycle/runtime_graph_lifecycle.dart';
import 'package:tuneberth/core/network/cloud115_gateway.dart';
import 'package:tuneberth/core/storage/app_preferences.dart';
import 'package:tuneberth/features/library/data/tuneberth_library_repository.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/playback/data/media_kit_playback_engine.dart';
import 'package:tuneberth/features/playback/domain/crossfade_control.dart';
import 'package:tuneberth/features/playback/domain/playback_engine.dart';
import 'package:tuneberth/features/playback/domain/playback_session_snapshot.dart';
import 'package:tuneberth/features/playback/domain/playback_source.dart';
import 'package:tuneberth/features/playback/domain/playback_transition.dart';
import 'package:tuneberth/features/playback/domain/system_media_session.dart';
import 'package:tuneberth/features/playback/presentation/playback_coordinator.dart';

const _tracks = [
  MusicTrack(
    id: 'cloud:a',
    sourceId: 'a',
    sourceType: MusicSourceType.cloud115,
    title: 'Cloud',
    duration: Duration(seconds: 30),
  ),
  MusicTrack(
    id: 'local:b',
    sourceId: 'local-b',
    sourceType: MusicSourceType.local,
    title: 'Local',
    filePath: '/must-not-read/audio.flac',
    duration: Duration(seconds: 30),
  ),
];

PlaybackSessionSnapshot _session() => PlaybackSessionSnapshot(
  queueIds: ['cloud:a', 'local:b', 'cloud:a'],
  currentIndex: 2,
  position: const Duration(microseconds: 12000123),
  nextUpIds: ['local:b'],
  shuffle: PlaybackShuffleSnapshot(
    historyIds: ['local:b', 'cloud:a', 'local:b', 'cloud:a'],
    cursor: 3,
    remainingIds: ['local:b'],
  ),
);

final class _Store extends InMemorySharedPreferencesStore {
  _Store() : super.empty();

  final writes = <String>[];

  @override
  Future<bool> setValue(String valueType, String key, Object value) {
    writes.add(key);
    return super.setValue(valueType, key, value);
  }

  @override
  Future<bool> remove(String key) {
    writes.add('remove:$key');
    return super.remove(key);
  }
}

final class _Repository extends Fake implements TuneberthLibraryRepository {
  final calls = <Symbol>[];

  @override
  dynamic noSuchMethod(Invocation invocation) {
    calls.add(invocation.memberName);
    throw StateError('Prepared playback cannot access repository services');
  }
}

final class _Gateway extends Fake implements Cloud115Gateway {
  int resolutions = 0;
  Completer<void>? resolveGate;
  Completer<void>? resolveEntered;

  @override
  int get sessionEpoch => 0;

  @override
  Future<PlaybackSource> resolvePlayback(
    String trackId, {
    String? pickCode,
    bool forceRefresh = false,
  }) async {
    resolutions++;
    resolveEntered?.complete();
    await resolveGate?.future;
    return PlaybackSource(
      trackId: trackId,
      uri: Uri.https('fixture.invalid', '/audio.flac'),
    );
  }
}

final class _Engine extends NoopPlaybackEngine
    implements PlaybackRateControl, SuccessorPlaybackControl {
  final stateEvents = StreamController<PlaybackState>.broadcast(sync: true);
  final transitionEvents = StreamController<PlaybackTransition>.broadcast(
    sync: true,
  );
  final settings = <String>[];
  int loads = 0;
  int plays = 0;
  int pauses = 0;
  int seeks = 0;
  int stops = 0;
  int preparations = 0;
  double actualRate = 1;
  Completer<void>? volumeGate;
  Object? volumeFailure;
  Object? rateFailure;
  PlaybackOccurrence? occurrence;
  PlaybackState state = const PlaybackState(status: PlaybackStatus.idle);

  @override
  Stream<PlaybackState> get states => stateEvents.stream;
  @override
  Stream<PlaybackTransition> get transitions => transitionEvents.stream;
  @override
  PlaybackOccurrence? get currentOccurrence => occurrence;
  @override
  SuccessorCapability get successorCapability =>
      const SuccessorCapability(nativeAvailable: true);
  @override
  bool get supportsPlaybackRate => true;
  @override
  double get playbackRate => actualRate;

  void emit(PlaybackState value) {
    state = value;
    stateEvents.add(value);
  }

  @override
  Future<void> setVolume(double value) async {
    settings.add('volume:$value');
    await volumeGate?.future;
    if (volumeFailure != null) throw volumeFailure!;
  }

  @override
  Future<void> setMuted(bool value) async => settings.add('mute:$value');
  @override
  Future<void> setPlaybackRate(double value) async {
    settings.add('rate:$value');
    if (rateFailure != null) throw rateFailure!;
    actualRate = value;
  }

  @override
  Future<List<AudioOutputDeviceInfo>> listAudioDevices() async => const [
    AudioOutputDeviceInfo(id: 'auto', label: 'System'),
  ];

  @override
  Future<void> setAudioDevice(String deviceId) async =>
      settings.add('device:$deviceId');

  @override
  Future<void> load(
    PlaybackSource source, {
    Duration position = Duration.zero,
  }) async {
    loads++;
    occurrence = PlaybackOccurrence(trackId: source.trackId);
    emit(
      PlaybackState(
        status: PlaybackStatus.paused,
        trackId: source.trackId,
        position: position,
        duration: const Duration(seconds: 30),
      ),
    );
  }

  @override
  Future<void> play() async {
    plays++;
    emit(state.copyWith(status: PlaybackStatus.playing));
  }

  @override
  Future<void> pause() async => pauses++;
  @override
  Future<void> seek(Duration position) async => seeks++;
  @override
  Future<void> stop() async => stops++;
  @override
  Future<PreparedSuccessor> prepareNext(SuccessorPlan plan) async {
    preparations++;
    return PreparedSuccessor(
      planToken: plan.planToken,
      level: SuccessorPreparationLevel.nativeQueued,
    );
  }

  @override
  Future<void> cancelPreparedNext([Object? planToken]) async {}
  @override
  Future<void> dispose() async {
    await stateEvents.close();
    await transitionEvents.close();
    await super.dispose();
  }
}

final class _Media implements SystemMediaSession {
  late SystemMediaControls controls;
  int publications = 0;
  int disposals = 0;

  @override
  void bindControls(SystemMediaControls value) => controls = value;
  @override
  Future<void> updateMetadata(MusicTrack? track) async => publications++;
  @override
  Future<void> updateQueueMetadata(List<MusicTrack> tracks, int index) async =>
      publications++;
  @override
  Future<void> updatePlaybackState(
    PlaybackState state, {
    bool canGoNext = false,
    bool canGoPrevious = false,
  }) async => publications++;
  @override
  Future<void> dispose() async => disposals++;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _Store store;
  late AppPreferences preferences;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    store = _Store();
    SharedPreferencesStorePlatform.instance = store;
    preferences = AppPreferences.fromSharedPreferences(
      await SharedPreferences.getInstance(),
    );
    await preferences.setPlaybackMode('shuffle');
    await preferences.setPlaybackRate(1.5);
    await preferences.setAudioOutputDevice('auto');
    await preferences.setPlaybackSession(_session());
    store.writes.clear();
  });

  test(
    'prepared hydration and native callbacks perform no I/O or persistence',
    () async {
      final lifecycle = RuntimeGraphLifecycle.preparing();
      final engine = _Engine();
      final media = _Media();
      final gateway = _Gateway();
      final repository = _Repository();
      final saved = preferences.playbackSession!.encode();
      var fileReads = 0;
      await IOOverrides.runZoned(
        () async {
          final playback = PlaybackCoordinator(
            engine: engine,
            cloudGateway: gateway,
            repository: repository,
            preferences: preferences,
            mediaSession: media,
            lifecycle: lifecycle,
          );
          await playback.hydratePreparedSession(
            snapshot: _session(),
            tracks: _tracks,
          );
          lifecycle.markPrepared();
          expect(playback.queue.map((track) => track.id), _session().queueIds);
          expect(playback.queueIndex, 2);
          expect(playback.position.inMicroseconds, 12000123);
          expect(playback.status, PlaybackStatus.paused);
          expect(playback.playbackRate, 1.5);
          for (final status in PlaybackStatus.values) {
            engine.emit(
              PlaybackState(
                status: status,
                trackId: 'cloud:a',
                position: const Duration(seconds: 29),
                errorMessage: status == PlaybackStatus.error ? 'expired' : null,
              ),
            );
          }
          engine.transitionEvents.add(
            PlaybackTransition(
              planToken: Object(),
              fromOccurrence: PlaybackOccurrence(trackId: 'cloud:a'),
              toOccurrence: PlaybackOccurrence(trackId: 'local:b'),
              incomingPosition: Duration.zero,
              outgoingFinalPosition: const Duration(seconds: 30),
            ),
          );
          expect(playback.position.inMicroseconds, 12000123);
          expect(playback.status, PlaybackStatus.paused);
          lifecycle.retire();
          await playback.close();
        },
        createFile: (path) {
          fileReads++;
          throw StateError('Prepared playback must not open audio or artwork');
        },
      );
      expect(fileReads, 0);
      expect(store.writes, isEmpty);
      expect(preferences.playbackSession!.encode(), saved);
      expect(repository.calls, isEmpty);
      expect(gateway.resolutions, 0);
      expect(
        engine.loads +
            engine.plays +
            engine.seeks +
            engine.pauses +
            engine.stops,
        0,
      );
      expect(engine.preparations, 0);
      expect(media.publications, 0);
      expect(media.disposals, 1);
      expect(
        engine.settings,
        containsAll(['volume:0.7', 'mute:false', 'device:auto', 'rate:1.5']),
      );
      await engine.dispose();
    },
  );

  test(
    'all ordinary controls reject a prepared graph before native work',
    () async {
      final lifecycle = RuntimeGraphLifecycle.preparing();
      final engine = _Engine();
      final media = _Media();
      final playback = PlaybackCoordinator(
        engine: engine,
        cloudGateway: _Gateway(),
        preferences: preferences,
        mediaSession: media,
        lifecycle: lifecycle,
      );
      addTearDown(() async {
        await playback.close();
        await engine.dispose();
      });
      await playback.hydratePreparedSession(
        snapshot: _session(),
        tracks: _tracks,
      );
      for (final action in <Future<void> Function()>[
        playback.play,
        playback.pause,
        playback.stop,
        playback.next,
        playback.previous,
        playback.togglePlayPause,
        playback.clearQueue,
        playback.flushSession,
        playback.toggleMute,
        playback.retryAudioSettingsSave,
        playback.cyclePlaybackMode,
        playback.restoreSession,
        playback.refreshAudioDevices,
        playback.retryAudioDevice,
        playback.reconnectSystemMedia,
        playback.republishSystemMedia,
        playback.clearHistory,
        () => playback.removeHistory('cloud:a'),
        () => playback.playQueue(_tracks),
        () => playback.playTrack(_tracks[0]),
        () => playback.playQueueIndex(1),
        () => playback.removeFromQueue(0),
        () => playback.removeTracksFromQueue({'cloud:a'}),
        () => playback.seek(Duration.zero),
        () => playback.seekLyric(Duration.zero),
        () => playback.setLyricOffset(Duration.zero),
        () => playback.setVolume(.2),
        () => playback.setPlaybackRate(2),
        () => playback.setAudioDevice('auto'),
        () => playback.setCrossfadeSettings(const CrossfadeSettings()),
        media.controls.play,
        media.controls.pause,
        media.controls.next,
        () => media.controls.setPlaybackRate!(2),
        () => playback.withLocalSourceRelocation<void>(
          affectedTrackIds: {'local:b'},
          commit: () async => (value: null, tracks: _tracks),
        ),
      ]) {
        await expectLater(action(), throwsStateError);
      }
      for (final action in <void Function()>[
        () => playback.addToQueue(_tracks[0]),
        () => playback.addTracksToQueue(_tracks),
        () => playback.playNext(_tracks[0]),
        () => playback.reorderQueue(0, 1),
        () => playback.updateLibraryTracks(_tracks),
        () => playback.setSleepTimer(after: const Duration(seconds: 1)),
        playback.invalidateCloudSuccessor,
      ]) {
        expect(action, throwsStateError);
      }
      await expectLater(playback.recentHistory(), throwsStateError);
      expect(store.writes, isEmpty);
      expect(media.publications, 0);
      expect(
        engine.loads +
            engine.plays +
            engine.seeks +
            engine.pauses +
            engine.stops,
        0,
      );
    },
  );

  test('activation retains exact logical session and only explicit play loads media', () async {
    final lifecycle = RuntimeGraphLifecycle.preparing();
    final engine = _Engine();
    final gateway = _Gateway();
    final playback = PlaybackCoordinator(
      engine: engine,
      cloudGateway: gateway,
      preferences: preferences,
      lifecycle: lifecycle,
    );
    addTearDown(() async {
      await playback.close();
      await engine.dispose();
    });
    await playback.hydratePreparedSession(
      snapshot: _session(),
      tracks: _tracks,
    );
    lifecycle.markPrepared();
    lifecycle.beginActivation();
    await expectLater(playback.play(), throwsStateError);
    lifecycle.activate();
    expect(engine.loads, 0);
    expect(store.writes, isEmpty);
    await playback.flushSession();
    expect(preferences.playbackSession!.encode(), _session().encode());
    await playback.play();
    expect(engine.loads, 1);
    expect(engine.plays, 1);
    expect(gateway.resolutions, 1);
    expect(playback.queueIndex, 2);
  });

  test(
    'missing rows reject preparation without pruning the durable session',
    () async {
      final lifecycle = RuntimeGraphLifecycle.preparing();
      final engine = _Engine();
      final playback = PlaybackCoordinator(
        engine: engine,
        cloudGateway: _Gateway(),
        preferences: preferences,
        lifecycle: lifecycle,
      );
      await expectLater(
        playback.hydratePreparedSession(
          snapshot: _session(),
          tracks: [_tracks[0]],
        ),
        throwsStateError,
      );
      expect(playback.queue, isEmpty);
      lifecycle.retire();
      await playback.close();
      expect(store.writes, isEmpty);
      expect(preferences.playbackSession!.encode(), _session().encode());
      expect(engine.loads, 0);
      await engine.dispose();
    },
  );

  test('failed prepared native settings propagate while close still releases lease', () async {
    for (final failRate in [false, true]) {
      final lifecycle = RuntimeGraphLifecycle.preparing();
      final failure = StateError('Native configuration rejected');
      final engine = _Engine();
      if (failRate) {
        engine.rateFailure = failure;
      } else {
        engine.volumeFailure = failure;
      }
      final media = _Media();
      final playback = PlaybackCoordinator(
        engine: engine,
        cloudGateway: _Gateway(),
        preferences: preferences,
        mediaSession: media,
        lifecycle: lifecycle,
      );
      await expectLater(
        playback.hydratePreparedSession(snapshot: _session(), tracks: _tracks),
        throwsA(same(failure)),
      );
      lifecycle.retire();
      await playback.close();
      expect(media.disposals, 1);
      expect(media.publications, 0);
      expect(store.writes, isEmpty);
      expect(preferences.playbackSession!.encode(), _session().encode());
      await engine.dispose();
    }
  });

  test(
    'close drains pending prepared native configuration without persistence',
    () async {
      final lifecycle = RuntimeGraphLifecycle.preparing();
      final engine = _Engine()..volumeGate = Completer<void>();
      final media = _Media();
      final playback = PlaybackCoordinator(
        engine: engine,
        cloudGateway: _Gateway(),
        preferences: preferences,
        mediaSession: media,
        lifecycle: lifecycle,
      );
      final hydration = playback.hydratePreparedSession(
        snapshot: _session(),
        tracks: _tracks,
      );
      final rejectedHydration = expectLater(hydration, throwsStateError);
      lifecycle.retire();
      var closed = false;
      final close = playback.close().then((_) => closed = true);
      await Future<void>.value();
      expect(closed, isFalse);
      expect(media.disposals, 0);
      engine.volumeGate!.complete();
      await close;
      await rejectedHydration;
      expect(store.writes, isEmpty);
      expect(media.disposals, 1);
      expect(engine.loads, 0);
      await engine.dispose();
    },
  );

  test(
    'retirement drains an accepted active setter and preserves its durable ACK',
    () async {
      final lifecycle = RuntimeGraphLifecycle.active();
      final engine = _Engine();
      final playback = PlaybackCoordinator(
        engine: engine,
        cloudGateway: _Gateway(),
        preferences: preferences,
        lifecycle: lifecycle,
      );
      await playback.restoreSession(availableTracks: _tracks);
      // Let the unrelated initial settings operation finish first.
      await playback.refreshAudioDevices();
      store.writes.clear();
      engine.volumeGate = Completer<void>();
      final accepted = playback.setVolume(.25);
      lifecycle.retire();
      await expectLater(playback.setVolume(.5), throwsStateError);
      final close = playback.close();
      engine.volumeGate!.complete();
      await accepted;
      await close;
      expect(preferences.volume, .25);
      expect(store.writes, contains('flutter.tuneberth.playback.volume'));
      await engine.dispose();
    },
  );

  test('retirement finishes an accepted source load but starts no automatic successor', () async {
    final lifecycle = RuntimeGraphLifecycle.active();
    final engine = _Engine();
    final gateway = _Gateway()
      ..resolveGate = Completer<void>()
      ..resolveEntered = Completer<void>();
    final media = _Media();
    final playback = PlaybackCoordinator(
      engine: engine,
      cloudGateway: gateway,
      preferences: preferences,
      mediaSession: media,
      lifecycle: lifecycle,
    );
    await playback.restoreSession(availableTracks: _tracks);
    final accepted = playback.play();
    await gateway.resolveEntered!.future;
    lifecycle.retire();
    final publicationsBeforeRetire = media.publications;
    gateway.resolveGate!.complete();
    await accepted;
    expect(engine.loads, 1);
    expect(engine.plays, 1);
    engine.emit(
      PlaybackState(
        status: PlaybackStatus.completed,
        trackId: 'cloud:a',
        duration: const Duration(seconds: 30),
        position: const Duration(seconds: 30),
      ),
    );
    await playback.close();
    expect(gateway.resolutions, 1);
    expect(engine.loads, 1);
    expect(engine.preparations, 0);
    expect(media.publications, publicationsBeforeRetire);
    await engine.dispose();
  });
}
