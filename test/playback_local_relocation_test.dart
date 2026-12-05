import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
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
import 'package:tuneberth/features/playback/domain/crossfade_control.dart';
import 'package:tuneberth/features/playback/domain/playback_engine.dart';
import 'package:tuneberth/features/playback/domain/playback_session_snapshot.dart';
import 'package:tuneberth/features/playback/domain/playback_source.dart';
import 'package:tuneberth/features/playback/domain/playback_transition.dart';
import 'package:tuneberth/features/playback/domain/system_media_session.dart';
import 'package:tuneberth/features/playback/presentation/playback_coordinator.dart';

class _Gate {
  final entered = Completer<void>();
  final released = Completer<void>();

  Future<void> hold() {
    if (!entered.isCompleted) entered.complete();
    return released.future;
  }

  void open() {
    if (!released.isCompleted) released.complete();
  }
}

class _Repository extends TuneberthLibraryRepository {
  _Repository({required super.database, required Open115Gateway gateway})
    : super(
        cloudGateway: gateway,
        localScanner: LocalLibraryScanner(
          metadataReader: LocalMetadataReader(),
        ),
      );

  _Gate? recordGate;

  @override
  Future<void> recordPlayback(
    String trackId, {
    int positionMs = 0,
    bool incrementPlayCount = false,
  }) async {
    final gate = recordGate;
    recordGate = null;
    await gate?.hold();
    await super.recordPlayback(
      trackId,
      positionMs: positionMs,
      incrementPlayCount: incrementPlayCount,
    );
  }
}

class _Session implements SystemMediaSession {
  bool disposed = false;
  @override
  void bindControls(SystemMediaControls controls) {}
  @override
  Future<void> updateMetadata(MusicTrack? track) async {}
  @override
  Future<void> updateQueueMetadata(
    List<MusicTrack> tracks,
    int currentIndex,
  ) async {}
  @override
  Future<void> updatePlaybackState(
    PlaybackState state, {
    bool canGoNext = false,
    bool canGoPrevious = false,
  }) async {}
  @override
  Future<void> dispose() async => disposed = true;
}

class _Engine
    implements
        PlaybackEngine,
        SuccessorPlaybackControl,
        CrossfadeControl,
        PlaybackRateControl {
  final stateEvents = StreamController<PlaybackState>.broadcast(sync: true);
  final identityEvents = StreamController<PlaybackTransition>.broadcast(
    sync: true,
  );
  final outgoingEvents = StreamController<OutgoingPlaybackEnded>.broadcast(
    sync: true,
  );
  final sources = <PlaybackSource>[];
  final loadPositions = <Duration>[];
  final events = <String>[];
  PlaybackState state = const PlaybackState(status: PlaybackStatus.idle);
  PlaybackOccurrence? occurrence;
  SuccessorPlan? prepared;
  _Gate? loadGate;
  _Gate? cancellationGate;
  Object? loadError;
  Object? cancellationError;
  bool commitOnCancel = false;
  bool nativeEnabled = false;
  bool emitPlaying = true;
  int pauses = 0;
  int plays = 0;
  int finishes = 0;
  int preparations = 0;
  int deviceReads = 0;
  OutgoingPlaybackEnded? endOnFinish;

  void emit(PlaybackState value) {
    state = value.copyWith(occurrenceToken: occurrence?.token);
    stateEvents.add(state);
  }

  void at(int seconds) =>
      emit(state.copyWith(position: Duration(seconds: seconds)));

  void commitPrepared({bool crossfade = false}) {
    final plan = prepared!;
    prepared = null;
    occurrence = plan.toOccurrence;
    identityEvents.add(
      PlaybackTransition(
        planToken: plan.planToken,
        fromOccurrence: plan.fromOccurrence,
        toOccurrence: plan.toOccurrence,
        incomingPosition: Duration.zero,
        outgoingFinalPosition: state.position,
        reason: crossfade
            ? PlaybackTransitionReason.crossfadeIdentityCommit
            : PlaybackTransitionReason.nativeIdentityCommit,
      ),
    );
    emit(
      PlaybackState(
        status: PlaybackStatus.playing,
        trackId: occurrence!.trackId,
        duration: const Duration(minutes: 2),
      ),
    );
  }

  @override
  Stream<PlaybackState> get states => stateEvents.stream;
  @override
  PlaybackOccurrence? get currentOccurrence => occurrence;
  @override
  Stream<PlaybackTransition> get transitions => identityEvents.stream;
  @override
  SuccessorCapability get successorCapability =>
      SuccessorCapability(nativeAvailable: nativeEnabled);
  @override
  Future<PreparedSuccessor> prepareNext(SuccessorPlan plan) async {
    preparations++;
    prepared = plan;
    return PreparedSuccessor(
      planToken: plan.planToken,
      level: SuccessorPreparationLevel.nativeQueued,
    );
  }

  @override
  Future<void> cancelPreparedNext([Object? planToken]) async {
    if (commitOnCancel && prepared != null) {
      commitOnCancel = false;
      commitPrepared();
    }
    if (planToken == null || identical(planToken, prepared?.planToken)) {
      prepared = null;
    }
    await cancellationGate?.hold();
    if (cancellationError case final error?) throw error;
  }

  @override
  CrossfadeSettings crossfadeSettings = const CrossfadeSettings();
  @override
  CrossfadeCapability get crossfadeCapability =>
      const CrossfadeCapability(available: true);
  @override
  Duration get successorPreparationLeadTime => const Duration(seconds: 15);
  @override
  Stream<OutgoingPlaybackEnded> get outgoingPlaybackEnded =>
      outgoingEvents.stream;
  @override
  Future<void> setCrossfadeSettings(CrossfadeSettings settings) async {
    events.add('crossfade');
    crossfadeSettings = settings;
  }

  @override
  Future<void> finishOutgoingPlayback() async {
    finishes++;
    final ended = endOnFinish;
    endOnFinish = null;
    if (ended != null) outgoingEvents.add(ended);
  }

  @override
  bool get supportsPlaybackRate => true;
  @override
  double playbackRate = 1;
  @override
  Future<void> setPlaybackRate(double rate) async {
    events.add('rate:$rate');
    playbackRate = rate;
  }

  @override
  Future<void> load(
    PlaybackSource source, {
    Duration position = Duration.zero,
  }) async {
    events.add('load:${source.trackId}');
    sources.add(source);
    loadPositions.add(position);
    occurrence = PlaybackOccurrence(trackId: source.trackId);
    final gate = loadGate;
    loadGate = null;
    await gate?.hold();
    if (loadError case final error?) throw error;
    emit(
      PlaybackState(
        status: PlaybackStatus.paused,
        trackId: source.trackId,
        position: position,
        duration: const Duration(minutes: 2),
      ),
    );
  }

  @override
  Future<void> play() async {
    events.add('play');
    plays++;
    if (emitPlaying) emit(state.copyWith(status: PlaybackStatus.playing));
  }

  @override
  Future<void> pause() async {
    events.add('pause');
    pauses++;
    emit(state.copyWith(status: PlaybackStatus.paused));
  }

  @override
  Future<void> seek(Duration position) async {
    events.add('seek:${position.inSeconds}');
    emit(state.copyWith(position: position));
  }

  @override
  Future<void> stop() async {
    events.add('stop');
    occurrence = null;
    emit(const PlaybackState(status: PlaybackStatus.idle));
  }

  @override
  Future<void> setVolume(double volume) async {}
  @override
  Future<void> setMuted(bool muted) async {}
  @override
  Future<List<AudioOutputDeviceInfo>> listAudioDevices() async {
    deviceReads++;
    return const [AudioOutputDeviceInfo(id: 'speakers', label: 'Speakers')];
  }

  @override
  Future<void> setAudioDevice(String deviceId) async =>
      events.add('device:$deviceId');
  @override
  Future<void> dispose() async {
    await stateEvents.close();
    await identityEvents.close();
    await outgoingEvents.close();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory directory;
  late MusicDatabase database;
  late AppPreferences preferences;
  late Open115Client client;
  late AuthSession auth;
  late Open115Gateway gateway;
  late _Repository repository;
  late _Engine engine;
  late _Session session;
  late PlaybackCoordinator playback;
  late List<MusicTrack> tracks;
  late List<MusicTrack> relocated;
  final gates = <_Gate>[];

  _Gate gate() {
    final value = _Gate();
    gates.add(value);
    return value;
  }

  Future<void> until(bool Function() condition) async {
    for (var i = 0; i < 2000 && !condition(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
    expect(
      condition(),
      isTrue,
      reason: 'Controlled relocation did not complete',
    );
  }

  Future<int> count(String id) async {
    await playback.flushSession();
    final entries = await database.getRecentHistory(limit: 100);
    return entries
            .where((entry) => entry.trackId == id)
            .firstOrNull
            ?.playCount ??
        0;
  }

  Future<({int value, List<MusicTrack> tracks})> commit() async {
    await database.upsertTracks(relocated);
    return (value: 7, tracks: relocated);
  }

  Future<int> relocate({Set<String>? affected}) =>
      playback.withLocalSourceRelocation<int>(
        affectedTrackIds: affected ?? tracks.map((track) => track.id).toSet(),
        commit: commit,
      );

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    preferences = await AppPreferences.load();
    directory = await Directory.systemTemp.createTemp(
      'tuneberth-playback-relocation-',
    );
    final before = await Directory(p.join(directory.path, 'before')).create();
    final after = await Directory(p.join(directory.path, 'after')).create();
    tracks = [];
    relocated = [];
    for (var i = 0; i < 4; i++) {
      final oldFile = await File(p.join(before.path, '$i.wav'))
          .writeAsBytes([0]);
      final newFile = await File(p.join(after.path, '$i.wav'))
          .writeAsBytes([0]);
      final track = MusicTrack(
        id: 'local:relocation-$i',
        sourceId: before.path,
        sourceType: MusicSourceType.local,
        title: 'Track $i',
        filePath: oldFile.path,
        duration: const Duration(minutes: 2),
        lyrics: '[00:00.00]zero\n[00:30.00]thirty',
      );
      tracks.add(track);
      relocated.add(
        track.copyWith(sourceId: after.path, filePath: newFile.path),
      );
    }
    database = await MusicDatabase.openInMemory();
    await database.upsertTracks(tracks);
    client = Open115Client();
    auth = AuthSession(tokenStore: InMemoryTokenStore(), client: client);
    gateway = Open115Gateway(authSession: auth, client: client);
    repository = _Repository(database: database, gateway: gateway);
    engine = _Engine();
    session = _Session();
    playback = PlaybackCoordinator(
      engine: engine,
      cloudGateway: gateway,
      repository: repository,
      preferences: preferences,
      mediaSession: session,
      random: Random(7),
    );
    await until(() => engine.deviceReads > 0);
    engine.events.clear();
  });

  tearDown(() async {
    for (final value in gates) {
      value.open();
    }
    gates.clear();
    repository.recordGate?.open();
    engine.loadError = null;
    engine.cancellationError = null;
    await playback.close();
    await engine.dispose();
    await database.close();
    gateway.dispose();
    auth.dispose();
    client.dispose();
    await directory.delete(recursive: true);
  });

  test('playing source reopens at its position and preserves logical history and offsets', () async {
    await playback.playQueue(tracks, startIndex: 1);
    engine.at(43);
    await playback.setLyricOffset(const Duration(seconds: 2));
    expect(await count(tracks[1].id), 1);
    final occurrence = engine.occurrence;
    final value = await relocate();
    expect(value, 7);
    expect(
      playback.queue.map((track) => track.filePath),
      relocated.map((track) => track.filePath),
    );
    expect(playback.queueIndex, 1);
    expect(playback.currentTrack!.id, tracks[1].id);
    expect(playback.position, const Duration(seconds: 43));
    expect(playback.isPlaying, isTrue);
    expect(engine.sources.last.uri, Uri.file(relocated[1].filePath));
    expect(engine.loadPositions.last, const Duration(seconds: 43));
    expect(engine.occurrence!.token, isNot(same(occurrence!.token)));
    expect(await count(tracks[1].id), 1);
    expect(await database.getLastPositionMs(tracks[1].id), 43000);
    expect(playback.lyricOffset, const Duration(seconds: 2));
    expect(
      preferences.playbackSession!.queueIds,
      tracks.map((track) => track.id),
    );
    expect(preferences.playbackSession!.currentIndex, 1);
  });

  test(
    'paused loaded source remains paused and resume does not add a play',
    () async {
      await playback.playQueue(tracks);
      engine.at(28);
      await playback.pause();
      final plays = engine.plays;
      await relocate();
      expect(playback.status, PlaybackStatus.paused);
      expect(playback.position, const Duration(seconds: 28));
      expect(engine.plays, plays);
      expect(engine.sources.last.uri, Uri.file(relocated.first.filePath));
      await playback.play();
      expect(await count(tracks.first.id), 1);
    },
  );

  test('unloaded restored selection never opens audio until its first explicit play', () async {
    await preferences.setPlaybackSession(
      PlaybackSessionSnapshot(
        queueIds: tracks.map((track) => track.id).toList(),
        currentIndex: 2,
        position: const Duration(seconds: 27),
      ),
    );
    await playback.restoreSession(availableTracks: tracks);
    await relocate();
    expect(engine.sources, isEmpty);
    expect(engine.pauses, 0);
    expect(playback.status, PlaybackStatus.paused);
    expect(playback.currentTrack!.filePath, relocated[2].filePath);
    expect(playback.position, const Duration(seconds: 27));
    expect(await count(tracks[2].id), 0);
    await playback.play();
    expect(engine.sources.single.uri, Uri.file(relocated[2].filePath));
    expect(engine.loadPositions.single, const Duration(seconds: 27));
    expect(await count(tracks[2].id), 1);
  });

  test(
    'unrelated current transport keeps playing while queued paths update',
    () async {
      await playback.playQueue(tracks);
      final token = engine.occurrence!.token;
      final waiting = gate();
      final changing = playback.withLocalSourceRelocation<int>(
        affectedTrackIds: {tracks[1].id},
        commit: () async {
          await waiting.hold();
          return (value: 1, tracks: [tracks.first, ...relocated.skip(1)]);
        },
      );
      await waiting.entered.future;
      engine.at(34);
      waiting.open();
      await changing;
      expect(engine.sources, hasLength(1));
      expect(engine.pauses, 0);
      expect(engine.occurrence!.token, same(token));
      expect(playback.position, const Duration(seconds: 34));
      expect(playback.isPlaying, isTrue);
      expect(playback.queue[1].filePath, relocated[1].filePath);
    },
  );

  test('rejected transaction resumes the original transport without a new play count', () async {
    await playback.playQueue(tracks);
    engine.at(19);
    final token = engine.occurrence!.token;
    await expectLater(
      playback.withLocalSourceRelocation<int>(
        affectedTrackIds: {tracks.first.id},
        commit: () async => throw StateError('fixture commit rejected'),
      ),
      throwsStateError,
    );
    expect(playback.isPlaying, isTrue);
    expect(playback.position, const Duration(seconds: 19));
    expect(playback.currentTrack!.filePath, tracks.first.filePath);
    expect(engine.occurrence!.token, same(token));
    expect(engine.sources, hasLength(1));
    expect(await count(tracks.first.id), 1);
    await relocate();
    expect(engine.sources.last.uri, Uri.file(relocated.first.filePath));
  });

  test('committed location survives reopen failure and retry retains the counted occurrence', () async {
    await playback.playQueue(tracks);
    engine.at(17);
    engine.loadError = StateError('fixture reopen failed');
    await expectLater(relocate(), throwsStateError);
    expect(playback.currentTrack!.filePath, relocated.first.filePath);
    expect(
      (await database.getTrackById(tracks.first.id))!.filePath,
      relocated.first.filePath,
    );
    expect(playback.status, PlaybackStatus.error);
    expect(playback.position, const Duration(seconds: 17));
    engine.loadError = null;
    await playback.play();
    expect(playback.isPlaying, isTrue);
    expect(engine.sources.last.uri, Uri.file(relocated.first.filePath));
    expect(await count(tracks.first.id), 1);
  });

  test(
    'history deletion suppression survives reopen, seek, pause and close',
    () async {
      await playback.playQueue(tracks);
      expect(await count(tracks.first.id), 1);
      await playback.clearHistory();
      await relocate();
      await playback.seek(const Duration(seconds: 46));
      await playback.pause();
      await playback.play();
      await playback.close();
      expect(await database.getRecentHistory(), isEmpty);
    },
  );

  test('synchronous gate rejects another relocation and replays stale UI controls in order', () async {
    await playback.playQueue(tracks);
    final waiting = gate();
    final changing = playback.withLocalSourceRelocation<int>(
      affectedTrackIds: tracks.map((track) => track.id).toSet(),
      commit: () async {
        await waiting.hold();
        return commit();
      },
    );
    var secondCommit = false;
    await expectLater(
      playback.withLocalSourceRelocation<int>(
        affectedTrackIds: {},
        commit: () async {
          secondCommit = true;
          return (value: 0, tracks: tracks);
        },
      ),
      throwsStateError,
    );
    await waiting.entered.future;
    final loads = engine.sources.length;
    final replacingQueue = playback.playQueue(tracks, startIndex: 2);
    final seeking = playback.seek(const Duration(seconds: 12));
    final pausing = playback.pause();
    playback.playNext(tracks[3]);
    expect(engine.sources.length, loads);
    expect(secondCommit, isFalse);
    waiting.open();
    await Future.wait([changing, replacingQueue, seeking, pausing]);
    expect(playback.currentTrack!.id, tracks[2].id);
    expect(playback.currentTrack!.filePath, relocated[2].filePath);
    expect(playback.position, const Duration(seconds: 12));
    expect(playback.status, PlaybackStatus.paused);
    expect(
      playback.queue[playback.queueIndex + 1].filePath,
      relocated[3].filePath,
    );
    expect(engine.sources.last.uri, Uri.file(relocated[2].filePath));
    expect(
      engine.events.sublist(engine.events.lastIndexOf('load:${tracks[2].id}')),
      ['load:${tracks[2].id}', 'play', 'seek:12', 'pause'],
    );
  });

  test(
    'failed deferred control does not strand subsequent controls or the gate',
    () async {
      await playback.playQueue(tracks);
      final waiting = gate();
      final changing = playback.withLocalSourceRelocation<int>(
        affectedTrackIds: {tracks.first.id},
        commit: () async {
          await waiting.hold();
          return commit();
        },
      );
      await waiting.entered.future;
      final invalidRate = expectLater(
        playback.setPlaybackRate(100),
        throwsArgumentError,
      );
      final pausing = playback.pause();
      waiting.open();
      await Future.wait([changing, invalidRate, pausing]);
      expect(playback.status, PlaybackStatus.paused);
      await relocate();
      expect(playback.status, PlaybackStatus.paused);
    },
  );

  test(
    'queued device, mode, rate and fade changes wait for committed sources',
    () async {
      await playback.playQueue(tracks);
      final waiting = gate();
      final changing = playback.withLocalSourceRelocation<int>(
        affectedTrackIds: {tracks.first.id},
        commit: () async {
          await waiting.hold();
          return commit();
        },
      );
      await waiting.entered.future;
      engine.events.clear();
      final device = playback.setAudioDevice('speakers');
      final rate = playback.setPlaybackRate(1.5);
      final mode = playback.cyclePlaybackMode();
      final fade = playback.setCrossfadeSettings(
        const CrossfadeSettings(enabled: true),
      );
      expect(engine.events, isEmpty);
      expect(playback.mode, PlaybackMode.repeatAll);
      waiting.open();
      await Future.wait([changing, device, rate, mode, fade]);
      expect(
        engine.events,
        containsAllInOrder([
          'load:${tracks.first.id}',
          'device:speakers',
          'rate:1.5',
          'crossfade',
        ]),
      );
      expect(playback.mode, PlaybackMode.repeatOne);
    },
  );

  test('next-up and actual shuffle history survive source reload', () async {
    await playback.cyclePlaybackMode();
    await playback.cyclePlaybackMode();
    expect(playback.mode, PlaybackMode.shuffle);
    await playback.playQueue(tracks);
    playback.playNext(tracks[3]);
    await relocate();
    await playback.next(autoAdvance: true);
    expect(playback.currentTrack!.id, tracks[3].id);
    await playback.previous();
    expect(playback.currentTrack!.id, tracks.first.id);
    expect(playback.currentTrack!.filePath, relocated.first.filePath);
  });

  test(
    'already issued source load and history writes finish before commit',
    () async {
      final loading = gate();
      engine.loadGate = loading;
      final playing = playback.playQueue(tracks);
      await loading.entered.future;
      final writing = gate();
      repository.recordGate = writing;
      var committed = false;
      final changing = playback.withLocalSourceRelocation<int>(
        affectedTrackIds: {tracks.first.id},
        commit: () async {
          committed = true;
          return commit();
        },
      );
      await Future<void>.delayed(Duration.zero);
      expect(committed, isFalse);
      loading.open();
      await playing;
      await writing.entered.future;
      expect(committed, isFalse);
      writing.open();
      await changing;
      expect(committed, isTrue);
      expect(await count(tracks.first.id), 1);
    },
  );

  test(
    'synchronous playing listeners cannot bypass relocation with seek or pause',
    () async {
      final loading = gate();
      engine.loadGate = loading;
      final playing = playback.playQueue(tracks);
      await loading.entered.future;
      final committing = gate();
      final changing = playback.withLocalSourceRelocation<int>(
        affectedTrackIds: {tracks.first.id},
        commit: () async {
          await committing.hold();
          return commit();
        },
      );
      Future<void>? seeking;
      Future<void>? pausing;
      var requested = false;
      void onPlaying() {
        if (requested || !playback.isPlaying) return;
        requested = true;
        seeking = playback.seek(const Duration(seconds: 23));
        pausing = playback.pause();
      }

      playback.addListener(onPlaying);
      loading.open();
      await playing;
      await committing.entered.future;
      expect(requested, isTrue);
      expect(
        engine.events.where((event) => event.startsWith('seek:')),
        isEmpty,
      );
      expect(
        engine.pauses,
        1,
        reason: 'Only relocation may pause the old path',
      );
      expect(playback.position, Duration.zero);
      committing.open();
      await changing;
      await Future.wait([seeking!, pausing!]);
      playback.removeListener(onPlaying);
      expect(engine.sources.last.uri, Uri.file(relocated.first.filePath));
      expect(
        engine.events.sublist(
          engine.events.lastIndexOf('load:${tracks.first.id}'),
        ),
        ['load:${tracks.first.id}', 'play', 'seek:23', 'pause'],
      );
      expect(playback.position, const Duration(seconds: 23));
      expect(playback.status, PlaybackStatus.paused);
      expect(await count(tracks.first.id), 1);
    },
  );

  test('deferred compound controls call private commands without waiting on their own gate', () async {
    await playback.playQueue(tracks);
    final committing = gate();
    final changing = playback.withLocalSourceRelocation<int>(
      affectedTrackIds: tracks.map((track) => track.id).toSet(),
      commit: () async {
        await committing.hold();
        return commit();
      },
    );
    await committing.entered.future;
    final selecting = playback.playTrack(tracks[1], contextQueue: tracks);
    final pausing = playback.togglePlayPause();
    final resuming = playback.togglePlayPause();
    final seeking = playback.seek(const Duration(seconds: 8));
    final restarting = playback.previous();
    final clearing = playback.clearQueue();
    committing.open();
    await Future.wait([
      changing,
      selecting,
      pausing,
      resuming,
      seeking,
      restarting,
      clearing,
    ]);
    expect(engine.sources.last.uri, Uri.file(relocated[1].filePath));
    expect(
      engine.events.sublist(engine.events.lastIndexOf('load:${tracks[1].id}')),
      [
        'load:${tracks[1].id}',
        'play',
        'pause',
        'play',
        'seek:8',
        'seek:0',
        'stop',
      ],
    );
    expect(playback.queue, isEmpty);
    expect(playback.status, PlaybackStatus.idle);
  });

  test('old occurrence state and delayed native transition cannot rewind the new transport', () async {
    engine.nativeEnabled = true;
    await playback.playQueue(tracks);
    engine.at(110);
    await until(() => engine.prepared != null);
    final oldPlan = engine.prepared!;
    final old = engine.occurrence!;
    await relocate();
    final selected = playback.currentTrack!.id;
    final position = playback.position;
    final status = playback.status;
    engine.stateEvents.add(
      PlaybackState(
        status: PlaybackStatus.completed,
        trackId: old.trackId,
        occurrenceToken: old.token,
        position: const Duration(minutes: 2),
      ),
    );
    engine.identityEvents.add(
      PlaybackTransition(
        planToken: oldPlan.planToken,
        fromOccurrence: oldPlan.fromOccurrence,
        toOccurrence: oldPlan.toOccurrence,
        incomingPosition: Duration.zero,
        outgoingFinalPosition: const Duration(minutes: 2),
      ),
    );
    await Future<void>.delayed(Duration.zero);
    expect(playback.currentTrack!.id, selected);
    expect(playback.position, position);
    expect(playback.status, status);
    expect(await count(tracks.first.id), 1);
  });

  test(
    'states from the paused old source cannot mutate the commit snapshot',
    () async {
      await playback.playQueue(tracks);
      engine.at(31);
      final old = engine.occurrence!;
      final waiting = gate();
      final changing = playback.withLocalSourceRelocation<int>(
        affectedTrackIds: {tracks.first.id},
        commit: () async {
          await waiting.hold();
          return commit();
        },
      );
      await waiting.entered.future;
      engine.stateEvents.add(
        PlaybackState(
          status: PlaybackStatus.completed,
          trackId: old.trackId,
          occurrenceToken: old.token,
          position: const Duration(minutes: 2),
        ),
      );
      expect(playback.position, const Duration(seconds: 31));
      waiting.open();
      await changing;
      expect(playback.currentTrack!.id, tracks.first.id);
      expect(playback.position, const Duration(seconds: 31));
      expect(playback.isPlaying, isTrue);
    },
  );

  test('native boundary reconciled during cancellation becomes the relocated current', () async {
    engine.nativeEnabled = true;
    await playback.playQueue(tracks);
    engine.at(110);
    await until(() => engine.prepared != null);
    engine.commitOnCancel = true;
    await relocate();
    expect(playback.currentTrack!.id, tracks[1].id);
    expect(playback.currentTrack!.filePath, relocated[1].filePath);
    expect(engine.sources.last.uri, Uri.file(relocated[1].filePath));
    expect(await count(tracks[1].id), 1);
  });

  test(
    'failed successor cleanup refuses commit and releases the relocation gate',
    () async {
      await playback.playQueue(tracks);
      engine.cancellationError = StateError('fixture cleanup failed');
      var committed = false;
      await expectLater(
        playback.withLocalSourceRelocation<int>(
          affectedTrackIds: {tracks.first.id},
          commit: () async {
            committed = true;
            return commit();
          },
        ),
        throwsStateError,
      );
      expect(committed, isFalse);
      expect(playback.currentTrack!.filePath, tracks.first.filePath);
      engine.cancellationError = null;
      await relocate();
      expect(playback.currentTrack!.filePath, relocated.first.filePath);
    },
  );

  for (final failCommit in [false, true]) {
    test(
      'close waits for the ${failCommit ? 'rejected' : 'committed'} operation and accepted controls',
      () async {
        await playback.playQueue(tracks);
        final waiting = gate();
        final changing = playback.withLocalSourceRelocation<int>(
          affectedTrackIds: {tracks.first.id},
          commit: () async {
            await waiting.hold();
            if (failCommit) throw StateError('fixture commit rejected');
            return commit();
          },
        );
        final outcome = failCommit
            ? expectLater(changing, throwsStateError)
            : changing.then<void>((_) {});
        await waiting.entered.future;
        final pausing = playback.pause();
        var closed = false;
        final closing = playback.close().then((_) => closed = true);
        await Future<void>.delayed(Duration.zero);
        expect(closed, isFalse);
        expect(session.disposed, isFalse);
        expect(engine.stateEvents.hasListener, isTrue);
        waiting.open();
        await Future.wait([outcome, pausing, closing]);
        expect(session.disposed, isTrue);
        expect(engine.stateEvents.hasListener, isFalse);
        expect(engine.state.status, PlaybackStatus.paused);
        expect(
          (await database.getTrackById(tracks.first.id))!.filePath,
          failCommit ? tracks.first.filePath : relocated.first.filePath,
        );
      },
    );
  }
}
