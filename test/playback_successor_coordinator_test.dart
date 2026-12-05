import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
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
import 'package:tuneberth/features/playback/domain/playback_source.dart';
import 'package:tuneberth/features/playback/domain/playback_transition.dart';
import 'package:tuneberth/features/playback/presentation/playback_coordinator.dart';

final class _SuccessorEngine
    implements PlaybackEngine, SuccessorPlaybackControl, CrossfadeControl {
  final stateEvents = StreamController<PlaybackState>.broadcast();
  final identityEvents = StreamController<PlaybackTransition>.broadcast(
    sync: true,
  );
  final loads = <PlaybackSource>[];
  final outgoingEvents = StreamController<OutgoingPlaybackEnded>.broadcast(
    sync: true,
  );
  @override
  CrossfadeSettings crossfadeSettings = const CrossfadeSettings();
  @override
  CrossfadeCapability get crossfadeCapability =>
      const CrossfadeCapability(available: true);
  @override
  Duration get successorPreparationLeadTime => crossfadeSettings.enabled
      ? const Duration(seconds: 20)
      : const Duration(seconds: 15);
  @override
  Stream<OutgoingPlaybackEnded> get outgoingPlaybackEnded =>
      outgoingEvents.stream;
  @override
  Future<void> setCrossfadeSettings(CrossfadeSettings settings) async {
    settings.validate();
    settingsRequests.add(settings);
    activeSettings++;
    maxActiveSettings = max(maxActiveSettings, activeSettings);
    try {
      await settingsGate?.future;
      if (settingsError case final error?) throw error;
      crossfadeSettings = settings;
      prepared = null;
    } finally {
      activeSettings--;
    }
  }

  final settingsRequests = <CrossfadeSettings>[];
  Completer<void>? settingsGate;
  Object? settingsError;
  int activeSettings = 0;
  int maxActiveSettings = 0;
  int cancellations = 0;
  int finishes = 0;

  OutgoingPlaybackEnded? endOnFinish;
  Object? finishError;
  @override
  Future<void> finishOutgoingPlayback() async {
    finishes++;
    if (finishError case final error?) throw error;
    final value = endOnFinish;
    endOnFinish = null;
    if (value != null) outgoingEvents.add(value);
  }

  final preparations = <SuccessorPlan>[];
  SuccessorPlan? prepared;
  PlaybackState state = const PlaybackState(status: PlaybackStatus.idle);
  PlaybackOccurrence? occurrence;
  bool failPreparation = false;
  bool commitOnCancel = false;
  Completer<void>? prepareGate;
  Completer<void>? cancelGate;
  Object? cancellationError;
  int plays = 0;
  int pauses = 0;

  @override
  SuccessorCapability get successorCapability =>
      const SuccessorCapability(nativeAvailable: true);
  @override
  PlaybackOccurrence? get currentOccurrence => occurrence;
  @override
  Stream<PlaybackState> get states => stateEvents.stream;
  @override
  Stream<PlaybackTransition> get transitions => identityEvents.stream;

  void emit(PlaybackState value) {
    state = value.copyWith(occurrenceToken: occurrence?.token);
    stateEvents.add(state);
  }

  void nearEnd() => emit(
    state.copyWith(
      status: PlaybackStatus.playing,
      position: const Duration(seconds: 24),
    ),
  );

  void commit({SuccessorPlan? stale, bool crossfade = false}) {
    final plan = stale ?? prepared!;
    prepared = null;
    occurrence = plan.toOccurrence;
    identityEvents.add(
      PlaybackTransition(
        planToken: plan.planToken,
        fromOccurrence: plan.fromOccurrence,
        toOccurrence: plan.toOccurrence,
        incomingPosition: Duration.zero,
        outgoingFinalPosition: const Duration(seconds: 30),
        reason: crossfade
            ? PlaybackTransitionReason.crossfadeIdentityCommit
            : PlaybackTransitionReason.nativeIdentityCommit,
      ),
    );
    emit(
      PlaybackState(
        status: PlaybackStatus.playing,
        trackId: plan.toOccurrence.trackId,
        duration: const Duration(seconds: 30),
      ),
    );
  }

  @override
  Future<PreparedSuccessor> prepareNext(SuccessorPlan plan) async {
    preparations.add(plan);
    prepared = plan;
    await prepareGate?.future;
    if (failPreparation) throw StateError('fixture prepare failure');
    return PreparedSuccessor(
      planToken: plan.planToken,
      level: SuccessorPreparationLevel.nativeQueued,
    );
  }

  @override
  Future<void> cancelPreparedNext([Object? token]) async {
    cancellations++;
    if (commitOnCancel && prepared != null) {
      commitOnCancel = false;
      commit();
    }
    if (token == null || identical(token, prepared?.planToken)) prepared = null;
    await cancelGate?.future;
    if (cancellationError case final error?) throw error;
  }

  @override
  Future<void> load(
    PlaybackSource source, {
    Duration position = Duration.zero,
  }) async {
    loads.add(source);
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
  Future<void> pause() async {
    pauses++;
    emit(state.copyWith(status: PlaybackStatus.paused));
  }

  @override
  Future<void> seek(Duration position) async =>
      emit(state.copyWith(position: position));
  @override
  Future<void> stop() async {
    occurrence = null;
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
  Future<void> dispose() async {
    await stateEvents.close();
    await identityEvents.close();
    await outgoingEvents.close();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory directory;
  late List<MusicTrack> tracks;
  late AppPreferences preferences;
  late Open115Client client;
  late AuthSession auth;
  late Open115Gateway gateway;
  late _SuccessorEngine engine;
  late PlaybackCoordinator coordinator;
  MusicDatabase? database;

  Future<void> until(bool Function() predicate) async {
    for (var i = 0; i < 300 && !predicate(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
    expect(predicate(), isTrue, reason: 'successor operation did not complete');
  }

  Future<void> settle() =>
      Future<void>.delayed(const Duration(milliseconds: 5));

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    preferences = await AppPreferences.load();
    directory = await Directory.systemTemp.createTemp('tuneberth-successor-');
    final file = await File('${directory.path}/a.wav').writeAsBytes([0]);
    tracks = [
      for (var i = 0; i < 4; i++)
        MusicTrack(
          id: 'local:$i',
          sourceId: 'test',
          sourceType: MusicSourceType.local,
          title: 'Track $i',
          filePath: file.path,
          duration: const Duration(seconds: 30),
          lyrics: '[00:00.00]Lyrics $i',
        ),
    ];
    client = Open115Client(
      httpClient: MockClient((_) async => http.Response('blocked', 500)),
    );
    auth = AuthSession(tokenStore: InMemoryTokenStore(), client: client);
    gateway = Open115Gateway(authSession: auth, client: client);
    engine = _SuccessorEngine();
    coordinator = PlaybackCoordinator(
      engine: engine,
      cloudGateway: gateway,
      preferences: preferences,
      random: Random(7),
    );
  });

  tearDown(() async {
    if (engine.prepareGate case final gate? when !gate.isCompleted) {
      gate.complete();
    }
    if (engine.cancelGate case final gate? when !gate.isCompleted) {
      gate.complete();
    }
    if (engine.settingsGate case final gate? when !gate.isCompleted) {
      gate.complete();
    }
    engine.cancellationError = null;
    engine.settingsError = null;
    await coordinator.close();
    await engine.dispose();
    await database?.close();
    database = null;
    gateway.dispose();
    auth.dispose();
    client.dispose();
    await directory.delete(recursive: true);
  });

  Future<SuccessorPlan> prepare() async {
    engine.nearEnd();
    await until(() => engine.prepared != null);
    return engine.prepared!;
  }

  Future<void> withHistory() async {
    await coordinator.close();
    database = await MusicDatabase.openInMemory();
    await database!.upsertTracks(tracks);
    final repository = TuneberthLibraryRepository(
      database: database!,
      cloudGateway: gateway,
      localScanner: LocalLibraryScanner(metadataReader: LocalMetadataReader()),
    );
    coordinator = PlaybackCoordinator(
      engine: engine,
      cloudGateway: gateway,
      preferences: preferences,
      repository: repository,
    );
  }

  Future<int> lastPosition(String id) => database!.getLastPositionMs(id);

  test(
    'crossfade preparation uses host lead time and explicit strategy',
    () async {
      await engine.setCrossfadeSettings(
        const CrossfadeSettings(enabled: true, duration: Duration(seconds: 8)),
      );
      await coordinator.playQueue(tracks);
      await settle();
      engine.emit(engine.state.copyWith(position: const Duration(seconds: 11)));
      await until(() => engine.prepared != null);
      expect(engine.prepared!.strategy, SuccessorTransitionStrategy.crossfade);
      expect(engine.prepared!.crossfadeDuration, const Duration(seconds: 8));
      expect(coordinator.queueIndex, 0);
    },
  );

  test('crossfade enable duration and disable replace the prepared plan immediately', () async {
    await coordinator.playQueue(tracks);
    await settle();
    final initial = await prepare();
    expect(initial.strategy, SuccessorTransitionStrategy.nativeQueue);
    await coordinator.setCrossfadeSettings(
      const CrossfadeSettings(enabled: true),
    );
    await until(() => engine.preparations.length == 2);
    final enabled = engine.prepared!;
    expect(enabled.strategy, SuccessorTransitionStrategy.crossfade);
    expect(enabled.crossfadeDuration, const Duration(seconds: 4));
    expect(enabled.toOccurrence.trackId, initial.toOccurrence.trackId);
    expect(enabled.planToken, isNot(same(initial.planToken)));
    await coordinator.setCrossfadeSettings(
      const CrossfadeSettings(enabled: true, duration: Duration(seconds: 9)),
    );
    await until(() => engine.preparations.length == 3);
    final longer = engine.prepared!;
    expect(longer.crossfadeDuration, const Duration(seconds: 9));
    expect(longer.toOccurrence.trackId, initial.toOccurrence.trackId);
    expect(longer.planToken, isNot(same(enabled.planToken)));
    await coordinator.setCrossfadeSettings(const CrossfadeSettings());
    await until(() => engine.preparations.length == 4);
    expect(engine.prepared!.strategy, SuccessorTransitionStrategy.nativeQueue);
    expect(engine.prepared!.crossfadeDuration, Duration.zero);
    expect(engine.prepared!.toOccurrence.trackId, initial.toOccurrence.trackId);
    expect(coordinator.currentTrack?.id, tracks[0].id);
    expect(engine.loads, hasLength(1));
  });

  test(
    'position events cannot prepare while cancellation or settings wait',
    () async {
      await coordinator.playQueue(tracks);
      await settle();
      await prepare();
      engine.cancelGate = Completer<void>();
      engine.settingsGate = Completer<void>();
      final before = engine.cancellations;
      final changing = coordinator.setCrossfadeSettings(
        const CrossfadeSettings(enabled: true),
      );
      await until(() => engine.cancellations > before);
      expect(engine.prepared, isNull);
      expect(engine.settingsRequests, isEmpty);
      engine.nearEnd();
      await settle();
      expect(engine.preparations, hasLength(1));
      engine.cancelGate!.complete();
      await until(() => engine.settingsRequests.length == 1);
      engine.nearEnd();
      await settle();
      expect(engine.preparations, hasLength(1));
      expect(engine.prepared, isNull);
      engine.settingsGate!.complete();
      await changing;
      await until(() => engine.preparations.length == 2);
      expect(engine.prepared!.strategy, SuccessorTransitionStrategy.crossfade);
    },
  );

  test(
    'concurrent crossfade settings serialize without intermediate preparation',
    () async {
      await coordinator.playQueue(tracks);
      await settle();
      await prepare();
      engine.settingsGate = Completer<void>();
      final first = coordinator.setCrossfadeSettings(
        const CrossfadeSettings(enabled: true),
      );
      await until(() => engine.settingsRequests.length == 1);
      final second = coordinator.setCrossfadeSettings(
        const CrossfadeSettings(enabled: true, duration: Duration(seconds: 8)),
      );
      final third = coordinator.setCrossfadeSettings(
        const CrossfadeSettings(duration: Duration(seconds: 8)),
      );
      engine.nearEnd();
      await settle();
      expect(engine.preparations, hasLength(1));
      expect(engine.settingsRequests, hasLength(1));
      engine.settingsGate!.complete();
      await Future.wait<void>([first, second, third]);
      await until(() => engine.preparations.length == 2);
      expect(engine.settingsRequests, hasLength(3));
      expect(engine.maxActiveSettings, 1);
      expect(engine.crossfadeSettings.enabled, isFalse);
      expect(engine.crossfadeSettings.duration, const Duration(seconds: 8));
      expect(
        engine.prepared!.strategy,
        SuccessorTransitionStrategy.nativeQueue,
      );
    },
  );

  test('crossfade changes retain next-up until actual advancement', () async {
    await coordinator.playQueue(tracks);
    await settle();
    coordinator.playNext(tracks[3]);
    final initial = await prepare();
    await coordinator.setCrossfadeSettings(
      const CrossfadeSettings(enabled: true),
    );
    await until(() => engine.preparations.length == 2);
    expect(engine.prepared!.toOccurrence.trackId, initial.toOccurrence.trackId);
    expect(engine.prepared!.toOccurrence.trackId, tracks[3].id);
    await coordinator.setCrossfadeSettings(const CrossfadeSettings());
    await until(() => engine.preparations.length == 3);
    expect(engine.prepared!.toOccurrence.trackId, tracks[3].id);
    await coordinator.next();
    expect(coordinator.currentTrack?.id, tracks[3].id);
  });

  test('crossfade changes preserve the original shuffle selection', () async {
    await coordinator.cyclePlaybackMode();
    await coordinator.cyclePlaybackMode();
    expect(coordinator.mode, PlaybackMode.shuffle);
    await coordinator.playQueue(tracks);
    await settle();
    final initial = await prepare();
    await coordinator.setCrossfadeSettings(
      const CrossfadeSettings(enabled: true),
    );
    await until(() => engine.preparations.length == 2);
    expect(engine.prepared!.toOccurrence.trackId, initial.toOccurrence.trackId);
    await coordinator.setCrossfadeSettings(
      const CrossfadeSettings(enabled: true, duration: Duration(seconds: 7)),
    );
    await until(() => engine.preparations.length == 3);
    expect(engine.prepared!.toOccurrence.trackId, initial.toOccurrence.trackId);
    await coordinator.next();
    expect(coordinator.currentTrack?.id, initial.toOccurrence.trackId);
  });

  test('failed crossfade setter re-prepares actual settings and later updates recover', () async {
    await coordinator.playQueue(tracks);
    await settle();
    final initial = await prepare();
    engine.settingsError = StateError('fixture settings failure');
    await expectLater(
      coordinator.setCrossfadeSettings(const CrossfadeSettings(enabled: true)),
      throwsStateError,
    );
    await until(() => engine.preparations.length == 2);
    expect(engine.prepared!.strategy, SuccessorTransitionStrategy.nativeQueue);
    expect(engine.prepared!.toOccurrence.trackId, initial.toOccurrence.trackId);
    expect(coordinator.isPlaying, isTrue);
    engine.settingsError = null;
    await coordinator.setCrossfadeSettings(
      const CrossfadeSettings(enabled: true),
    );
    await until(() => engine.preparations.length == 3);
    expect(engine.prepared!.strategy, SuccessorTransitionStrategy.crossfade);
  });

  test(
    'failed successor cleanup rejects settings and pauses without preparing',
    () async {
      await coordinator.playQueue(tracks);
      await settle();
      await prepare();
      engine.cancellationError = StateError('fixture cancellation failure');
      await expectLater(
        coordinator.setCrossfadeSettings(
          const CrossfadeSettings(enabled: true),
        ),
        throwsStateError,
      );
      await settle();
      expect(engine.settingsRequests, isEmpty);
      expect(engine.preparations, hasLength(1));
      expect(engine.prepared, isNull);
      expect(engine.pauses, greaterThan(0));
      expect(coordinator.isPlaying, isFalse);
      expect(coordinator.playbackFailure, isNotNull);
      engine.cancellationError = null;
      await coordinator.setCrossfadeSettings(
        const CrossfadeSettings(enabled: true),
      );
      expect(engine.preparations, hasLength(1));
      await coordinator.play();
      await until(() => engine.preparations.length == 2);
      expect(engine.prepared!.strategy, SuccessorTransitionStrategy.crossfade);
    },
  );

  test(
    'close drains active settings and rejects queued changes before detaching',
    () async {
      await coordinator.playQueue(tracks);
      await settle();
      await prepare();
      engine.settingsGate = Completer<void>();
      final active = coordinator.setCrossfadeSettings(
        const CrossfadeSettings(enabled: true),
      );
      await until(() => engine.settingsRequests.length == 1);
      final queued = coordinator.setCrossfadeSettings(
        const CrossfadeSettings(enabled: true, duration: Duration(seconds: 7)),
      );
      final rejected = expectLater(queued, throwsStateError);
      var closed = false;
      final closing = coordinator.close().then((_) => closed = true);
      await settle();
      expect(closed, isFalse);
      expect(engine.finishes, 0);
      expect(engine.stateEvents.hasListener, isTrue);
      engine.settingsGate!.complete();
      await active;
      await rejected;
      await closing;
      expect(engine.settingsRequests, hasLength(1));
      expect(engine.preparations, hasLength(1));
      expect(engine.finishes, 1);
      expect(engine.stateEvents.hasListener, isFalse);
      expect(engine.identityEvents.hasListener, isFalse);
      await expectLater(
        coordinator.setCrossfadeSettings(const CrossfadeSettings()),
        throwsStateError,
      );
    },
  );

  test(
    'outgoing tail finalizes history once without changing incoming timeline',
    () async {
      await withHistory();
      await coordinator.playQueue(tracks);
      await settle();
      final plan = await prepare();
      engine.commit(crossfade: true);
      await until(() => coordinator.isPlaying && coordinator.queueIndex == 1);
      await until(() => database != null);
      engine.outgoingEvents.add(
        OutgoingPlaybackEnded(
          occurrence: plan.fromOccurrence,
          finalPosition: const Duration(seconds: 29),
          completed: false,
        ),
      );
      await until(() => coordinator.isPlaying);
      // Await the actual database write rather than relying on stream delivery.
      for (
        var i = 0;
        i < 100 && await lastPosition(tracks[0].id) != 29000;
        i++
      ) {
        await settle();
      }
      expect(await lastPosition(tracks[0].id), 29000);
      final before = await database!.getRecentHistory();
      engine.outgoingEvents.add(
        OutgoingPlaybackEnded(
          occurrence: plan.fromOccurrence,
          finalPosition: Duration.zero,
          completed: true,
        ),
      );
      await settle();
      expect(await lastPosition(tracks[0].id), 29000);
      expect(coordinator.currentTrack!.id, tracks[1].id);
      expect(coordinator.position, Duration.zero);
      expect(
        before.where((entry) => entry.trackId == tracks[0].id).single.playCount,
        1,
      );
      expect(
        before.where((entry) => entry.trackId == tracks[1].id).single.playCount,
        1,
      );
    },
  );

  test('repeat-one outgoing completion cannot overwrite the new occurrence progress', () async {
    await withHistory();
    await coordinator.cyclePlaybackMode();
    await coordinator.playQueue(tracks);
    await settle();
    final plan = await prepare();
    engine.commit(crossfade: true);
    await settle();
    await coordinator.seek(const Duration(seconds: 7));
    await coordinator.pause();
    engine.outgoingEvents.add(
      OutgoingPlaybackEnded(
        occurrence: plan.fromOccurrence,
        finalPosition: const Duration(seconds: 30),
        completed: true,
      ),
    );
    await coordinator.close();
    expect(await lastPosition(tracks[0].id), 7000);
    final history = (await database!.getRecentHistory()).single;
    expect(history.playCount, 2);
    expect(coordinator.position, const Duration(seconds: 7));
  });

  test(
    'coordinator close awaits the outgoing history boundary before unsubscribe',
    () async {
      await withHistory();
      await coordinator.playQueue(tracks);
      await settle();
      final plan = await prepare();
      engine.commit(crossfade: true);
      await settle();
      engine.endOnFinish = OutgoingPlaybackEnded(
        occurrence: plan.fromOccurrence,
        finalPosition: const Duration(seconds: 28),
        completed: false,
      );
      await coordinator.close();
      expect(await lastPosition(tracks[0].id), 28000);
    },
  );

  test('tail shutdown failure still detaches coordinator listeners', () async {
    await coordinator.playQueue(tracks);
    await settle();
    engine.finishError = StateError('tail shutdown failed');
    await coordinator.close();
    expect(engine.stateEvents.hasListener, isFalse);
    expect(engine.identityEvents.hasListener, isFalse);
    expect(engine.outgoingEvents.hasListener, isFalse);
  });

  test(
    'native identity advances queue and lyrics without reopening media',
    () async {
      await coordinator.playQueue(tracks);
      await settle();
      expect(engine.preparations, isEmpty);
      final plan = await prepare();
      expect(plan.toOccurrence.trackId, tracks[1].id);
      expect(coordinator.currentTrack?.id, tracks[0].id);
      expect(engine.loads, hasLength(1));
      engine.commit();
      await settle();
      expect(coordinator.queueIndex, 1);
      expect(coordinator.currentTrack?.id, tracks[1].id);
      expect(coordinator.lyrics.lines.single.text, 'Lyrics 1');
      expect(coordinator.position, Duration.zero);
      expect(coordinator.isPlaying, isTrue);
      expect(engine.loads, hasLength(1));
      expect(preferences.playbackSession?.currentIndex, 1);
    },
  );

  test(
    'repeat-one creates a new occurrence and manual next still moves',
    () async {
      await coordinator.cyclePlaybackMode(); // repeatAll -> repeatOne
      await coordinator.playQueue(tracks);
      await settle();
      final plan = await prepare();
      expect(plan.toOccurrence.trackId, tracks[0].id);
      expect(
        identical(plan.fromOccurrence.token, plan.toOccurrence.token),
        isFalse,
      );
      engine.commit();
      await settle();
      await coordinator.next();
      expect(coordinator.currentTrack?.id, tracks[1].id);
      expect(engine.loads, hasLength(2));
    },
  );

  test(
    'preparation never consumes next-up, seek preserves it for manual next',
    () async {
      await coordinator.playQueue(tracks);
      await settle();
      coordinator.playNext(tracks[3]);
      final plan = await prepare();
      expect(plan.toOccurrence.trackId, tracks[3].id);
      await coordinator.seek(Duration.zero);
      expect(engine.prepared, isNull);
      await coordinator.next();
      expect(coordinator.currentTrack?.id, tracks[3].id);
    },
  );

  test(
    'pause cancels preparation without consuming the shuffle draw',
    () async {
      await coordinator.cyclePlaybackMode(); // repeatOne
      await coordinator.cyclePlaybackMode(); // shuffle
      await coordinator.playQueue(tracks);
      await settle();
      final plan = await prepare();
      await coordinator.pause();
      expect(engine.prepared, isNull);
      expect(coordinator.currentTrack?.id, tracks[0].id);
      await coordinator.next();
      expect(coordinator.currentTrack?.id, plan.toOccurrence.trackId);
    },
  );

  test('sleep after track revokes native successor before EOF', () async {
    await coordinator.playQueue(tracks);
    await settle();
    await prepare();
    coordinator.setSleepTimer(afterCurrentTrack: true);
    expect(engine.prepared, isNull);
    engine.emit(engine.state.copyWith(status: PlaybackStatus.completed));
    await settle();
    expect(coordinator.queueIndex, 0);
    expect(coordinator.sleepAfterCurrentTrack, isFalse);
    expect(engine.loads, hasLength(1));
  });

  test(
    'failed native preparation keeps current playing and normal EOF works',
    () async {
      engine.failPreparation = true;
      await coordinator.playQueue(tracks);
      await settle();
      engine.nearEnd();
      await until(() => engine.preparations.isNotEmpty);
      await settle();
      expect(coordinator.isPlaying, isTrue);
      expect(coordinator.errorMessage, isNull);
      engine.emit(engine.state.copyWith(status: PlaybackStatus.completed));
      await until(() => engine.loads.length == 2);
      expect(coordinator.queueIndex, 1);
    },
  );

  test(
    'queue removal and late identity cannot resurrect deleted successor',
    () async {
      await coordinator.playQueue(tracks);
      await settle();
      final plan = await prepare();
      await coordinator.removeFromQueue(1);
      expect(engine.prepared, isNull);
      engine.commit(stale: plan);
      await until(() => coordinator.status == PlaybackStatus.error);
      expect(coordinator.currentTrack?.id, tracks[0].id);
      expect(
        coordinator.queue.any((track) => track.id == tracks[1].id),
        isFalse,
      );
      expect(engine.pauses, greaterThan(0));
    },
  );

  test(
    'late prepare completion cannot replace a manually selected source',
    () async {
      final gate = Completer<void>();
      engine.prepareGate = gate;
      await coordinator.playQueue(tracks);
      await settle();
      await prepare();
      await coordinator.playQueueIndex(2);
      gate.complete();
      await settle();
      expect(coordinator.currentTrack?.id, tracks[2].id);
      expect(engine.prepared, isNull);
      expect(engine.loads, hasLength(2));
    },
  );

  test(
    'external focus pause revokes and resumes the same planned successor',
    () async {
      await coordinator.playQueue(tracks);
      await settle();
      final oldPlan = await prepare();
      engine.emit(engine.state.copyWith(status: PlaybackStatus.paused));
      await until(() => engine.prepared == null);
      await engine.play();
      await until(() => engine.preparations.length == 2);
      expect(
        engine.prepared?.toOccurrence.trackId,
        oldPlan.toOccurrence.trackId,
      );
      expect(identical(engine.prepared?.planToken, oldPlan.planToken), isFalse);
    },
  );

  test(
    'a rejected late identity cannot pause a newer manual selection',
    () async {
      await coordinator.playQueue(tracks);
      await settle();
      final stale = await prepare();
      await coordinator.removeFromQueue(1);
      final gate = Completer<void>();
      engine.cancelGate = gate;
      engine.commit(stale: stale);
      await settle();
      final replacement = coordinator.playQueueIndex(1);
      await settle();
      final pausesBeforeRelease = engine.pauses;
      gate.complete();
      await replacement;
      await settle();
      expect(coordinator.currentTrack?.id, tracks[2].id);
      expect(coordinator.isPlaying, isTrue);
      // Exactly the intentional source-replacement pause is allowed. The old
      // rejected transition must not add another pause after the newer load.
      expect(engine.pauses, lessThanOrEqualTo(pausesBeforeRelease + 1));
      expect(coordinator.playbackFailure, isNull);
    },
  );

  test('late cancellation failure cannot overwrite the next source', () async {
    await coordinator.playQueue(tracks);
    await settle();
    await prepare();
    final gate = Completer<void>();
    engine.cancelGate = gate;
    coordinator.reorderQueue(2, 4);
    engine.cancellationError = StateError('old cancellation failed');
    final replacement = coordinator.playQueueIndex(1);
    gate.complete();
    await replacement;
    engine.cancellationError = null;
    await settle();
    expect(coordinator.currentTrack?.id, tracks[1].id);
    expect(coordinator.isPlaying, isTrue);
    expect(coordinator.playbackFailure, isNull);
  });

  test('a delayed pause cannot pause a newer manual selection', () async {
    await coordinator.playQueue(tracks);
    await settle();
    await prepare();
    final gate = Completer<void>();
    engine.cancelGate = gate;
    final pausing = coordinator.pause();
    final replacement = coordinator.playQueueIndex(2);
    gate.complete();
    await Future.wait([pausing, replacement]);
    await settle();
    expect(coordinator.currentTrack?.id, tracks[2].id);
    expect(coordinator.isPlaying, isTrue);
    expect(coordinator.playbackFailure, isNull);
  });

  test('a source version update replaces the native candidate', () async {
    await coordinator.playQueue(tracks);
    await settle();
    final oldPlan = await prepare();
    final replacement = await File('${directory.path}/replacement.wav')
        .writeAsBytes([1]);
    final updated = tracks[1].copyWith(
      filePath: replacement.path,
      fileSize: 1,
      modifiedAt: 123,
    );
    coordinator.updateLibraryTracks([tracks[0], updated]);
    // Revocation is synchronous, even when re-resolving the new source waits.
    expect(engine.prepared, isNull);
    await until(() => engine.preparations.length == 2);
    final newPlan = engine.prepared!;
    expect(newPlan.source.uri, Uri.file(replacement.path));
    expect(identical(oldPlan.planToken, newPlan.planToken), isFalse);
    engine.commit();
    await settle();
    expect(coordinator.currentTrack, same(updated));
    expect(coordinator.isPlaying, isTrue);
    expect(engine.loads, hasLength(1));
  });

  test(
    'metadata enrichment keeps the already prepared native source',
    () async {
      await coordinator.playQueue(tracks);
      await settle();
      final plan = await prepare();
      final updated = tracks[1].copyWith(
        title: 'Enriched title',
        lyrics: '[00:00.00]Enriched lyric',
        duration: const Duration(seconds: 32),
      );
      coordinator.updateLibraryTracks([updated]);
      await settle();
      expect(engine.prepared, same(plan));
      expect(engine.preparations, hasLength(1));
      engine.commit();
      await settle();
      expect(coordinator.currentTrack?.title, 'Enriched title');
      expect(coordinator.lyrics.lines.single.text, 'Enriched lyric');
      expect(engine.loads, hasLength(1));
    },
  );

  test(
    'pause reconciles an already loaded native boundary before revocation',
    () async {
      await coordinator.playQueue(tracks);
      await settle();
      await prepare();
      engine.commitOnCancel = true;
      await coordinator.pause();
      await settle();
      expect(coordinator.currentTrack?.id, tracks[1].id);
      expect(coordinator.status, PlaybackStatus.paused);
      expect(coordinator.playbackFailure, isNull);
      expect(engine.loads, hasLength(1));
    },
  );

  test('old same-track states cannot enter a new repeat occurrence', () async {
    await coordinator.cyclePlaybackMode(); // repeatOne
    await coordinator.playQueue(tracks);
    await settle();
    final plan = await prepare();
    final positions = <Duration>[];
    coordinator.addListener(() => positions.add(coordinator.position));
    // Both old states are queued before the synchronous identity commit.
    engine.emit(engine.state.copyWith(position: const Duration(seconds: 29)));
    engine.emit(engine.state.copyWith(status: PlaybackStatus.completed));
    engine.commit();
    expect(
      identical(engine.currentOccurrence?.token, plan.toOccurrence.token),
      isTrue,
    );
    await settle();
    expect(positions, isNot(contains(const Duration(seconds: 29))));
    expect(coordinator.position, Duration.zero);
    expect(coordinator.isPlaying, isTrue);
    expect(engine.loads, hasLength(1));
    expect(engine.preparations, hasLength(1));
  });
}
