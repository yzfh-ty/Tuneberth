import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:tuneberth/core/auth/auth_session.dart';
import 'package:tuneberth/core/auth/token_store.dart';
import 'package:tuneberth/core/network/open115_client.dart';
import 'package:tuneberth/core/network/open115_gateway.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/playback/domain/playback_engine.dart';
import 'package:tuneberth/features/playback/domain/playback_source.dart';
import 'package:tuneberth/features/playback/domain/system_media_session.dart';
import 'package:tuneberth/features/playback/presentation/playback_coordinator.dart';

class _DelayedEngine implements PlaybackEngine {
  final _states = StreamController<PlaybackState>.broadcast(sync: true);
  PlaybackState current = const PlaybackState(status: PlaybackStatus.idle);
  Completer<void>? stopGate;
  bool failLoad = false;
  int playCalls = 0;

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
    if (failLoad) throw StateError('decode failed');
    emit(
      PlaybackState(
        status: PlaybackStatus.paused,
        trackId: source.trackId,
        position: position,
        duration: const Duration(minutes: 3),
      ),
    );
  }

  @override
  Future<void> play() async {
    playCalls++;
    emit(current.copyWith(status: PlaybackStatus.playing));
  }

  @override
  Future<void> pause() async {
    emit(current.copyWith(status: PlaybackStatus.paused));
  }

  @override
  Future<void> seek(Duration position) async {
    emit(current.copyWith(position: position));
  }

  @override
  Future<void> stop() async {
    await stopGate?.future;
    // Models a late platform stop event after another track has been loaded.
    emit(const PlaybackState(status: PlaybackStatus.idle));
  }

  @override
  Future<void> setVolume(double volume) async {}

  @override
  Future<void> setMuted(bool muted) async {}

  @override
  Future<List<AudioOutputDeviceInfo>> listAudioDevices() async => const [];

  @override
  Future<void> setAudioDevice(String deviceId) async {}

  @override
  Future<void> dispose() => _states.close();
}

class _MediaSession implements SystemMediaSession {
  SystemMediaControls? controls;
  MusicTrack? track;
  PlaybackState? state;
  bool failUpdates = false;
  Future<void> Function(PlaybackState)? onStateUpdate;

  @override
  void bindControls(SystemMediaControls controls) => this.controls = controls;

  @override
  Future<void> updateMetadata(MusicTrack? track) async {
    if (failUpdates) throw StateError('OS metadata unavailable');
    this.track = track;
  }

  @override
  Future<void> updateQueueMetadata(
    List<MusicTrack> tracks,
    int currentIndex,
  ) async {
    if (failUpdates) throw StateError('OS queue unavailable');
  }

  @override
  Future<void> updatePlaybackState(
    PlaybackState state, {
    bool canGoNext = false,
    bool canGoPrevious = false,
  }) async {
    if (failUpdates) throw StateError('OS state unavailable');
    await onStateUpdate?.call(state);
    this.state = state;
  }

  @override
  Future<void> dispose() async => controls = null;
}

void main() {
  late Directory temporaryDirectory;
  late List<MusicTrack> tracks;
  late _DelayedEngine engine;
  late _MediaSession mediaSession;
  late Open115Client client;
  late AuthSession authSession;
  late PlaybackCoordinator coordinator;
  var coordinatorDisposed = false;

  setUp(() async {
    temporaryDirectory = await Directory.systemTemp.createTemp(
      'tuneberth_media_race_',
    );
    tracks = [];
    for (var i = 0; i < 2; i++) {
      final file = File(p.join(temporaryDirectory.path, 'track-$i.mp3'));
      await file.writeAsBytes([0]);
      tracks.add(
        MusicTrack(
          id: 'local:$i',
          sourceId: file.path,
          sourceType: MusicSourceType.local,
          title: 'Track $i',
          filePath: file.path,
          duration: const Duration(minutes: 3),
        ),
      );
    }
    engine = _DelayedEngine();
    mediaSession = _MediaSession();
    client = Open115Client();
    authSession = AuthSession(tokenStore: InMemoryTokenStore(), client: client);
    coordinator = PlaybackCoordinator(
      engine: engine,
      cloudGateway: Open115Gateway(authSession: authSession, client: client),
      mediaSession: mediaSession,
    );
    coordinatorDisposed = false;
  });

  tearDown(() async {
    if (!coordinatorDisposed) coordinator.dispose();
    await engine.dispose();
    authSession.dispose();
    client.dispose();
    await temporaryDirectory.delete(recursive: true);
  });

  test(
    'a delayed stop cannot clear a newer track or its system metadata',
    () async {
      await coordinator.playQueue(tracks);
      engine.stopGate = Completer<void>();
      final stopping = coordinator.stop();
      await coordinator.playQueue(tracks, startIndex: 1);
      expect(coordinator.currentTrack?.id, tracks[1].id);
      expect(coordinator.isPlaying, isTrue);

      engine.stopGate!.complete();
      await stopping;
      await Future<void>.delayed(Duration.zero);

      expect(coordinator.currentTrack?.id, tracks[1].id);
      expect(coordinator.state.trackId, tracks[1].id);
      expect(coordinator.isPlaying, isTrue);
      expect(mediaSession.track?.id, tracks[1].id);
      expect(mediaSession.state?.status, PlaybackStatus.playing);
    },
  );

  test(
    'disposing while a stop is pending does not notify disposed listeners',
    () async {
      await coordinator.playQueue(tracks);
      engine.stopGate = Completer<void>();
      final stopping = coordinator.stop();
      coordinator.dispose();
      coordinatorDisposed = true;

      engine.stopGate!.complete();
      await expectLater(stopping, completes);
    },
  );

  test(
    'buffering after pause keeps system controls paused until explicit play',
    () async {
      await coordinator.playQueue(tracks);
      await mediaSession.controls!.pause();
      engine.emit(engine.current.copyWith(status: PlaybackStatus.loading));
      await Future<void>.delayed(Duration.zero);

      expect(coordinator.status, PlaybackStatus.paused);
      expect(mediaSession.state?.status, PlaybackStatus.paused);
      final playCalls = engine.playCalls;
      await mediaSession.controls!.play();
      expect(engine.playCalls, playCalls + 1);
      expect(coordinator.isPlaying, isTrue);
    },
  );

  test(
    'disposing during a failed load system update does not notify listeners',
    () async {
      final entered = Completer<void>();
      final release = Completer<void>();
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      engine.failLoad = true;
      mediaSession.onStateUpdate = (state) async {
        if (state.status == PlaybackStatus.error) {
          if (!entered.isCompleted) entered.complete();
          await release.future;
        }
      };
      final playing = coordinator.playQueue(tracks);
      await entered.future;
      coordinator.dispose();
      coordinatorDisposed = true;
      release.complete();
      await expectLater(playing, completes);
    },
  );

  test(
    'optional system session update failures do not prevent audio playback',
    () async {
      mediaSession.failUpdates = true;
      await expectLater(coordinator.playQueue(tracks), completes);

      expect(coordinator.isPlaying, isTrue);
      await mediaSession.controls!.pause();
      expect(coordinator.status, PlaybackStatus.paused);
      await mediaSession.controls!.play();
      expect(coordinator.isPlaying, isTrue);
    },
  );

  test(
    'repeated system play commands keep playback running without toggling',
    () async {
      await coordinator.playQueue(tracks);
      final playCalls = engine.playCalls;

      await mediaSession.controls!.play();
      await mediaSession.controls!.play();

      expect(coordinator.isPlaying, isTrue);
      expect(engine.playCalls, playCalls);
      await mediaSession.controls!.pause();
      await mediaSession.controls!.play();
      await mediaSession.controls!.play();
      expect(engine.playCalls, playCalls + 1);
      expect(coordinator.isPlaying, isTrue);
    },
  );
}
