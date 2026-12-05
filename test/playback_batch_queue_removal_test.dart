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
import 'package:tuneberth/features/library/data/local_audio_file_import.dart';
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory directory;
  late MusicDatabase database;
  late AppPreferences preferences;
  late Open115Client client;
  late AuthSession auth;
  late _HistoryRepository repository;
  late _Engine engine;
  late _MediaSession media;
  late PlaybackCoordinator playback;
  late List<MusicTrack> tracks;

  Future<void> until(bool Function() predicate) async {
    for (var attempt = 0; attempt < 200 && !predicate(); attempt++) {
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
    expect(
      predicate(),
      isTrue,
      reason: 'The controlled operation did not complete',
    );
  }

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    preferences = await AppPreferences.load();
    directory = await Directory.systemTemp.createTemp(
      'tuneberth_queue_remove_',
    );
    database = await MusicDatabase.openInMemory();
    tracks = [
      for (var index = 0; index < 5; index++)
        LocalAudioFileImport.standalone(
          MusicTrack(
            id: 'local:$index',
            sourceId: 'fixture',
            sourceType: MusicSourceType.local,
            title: 'Track $index',
            duration: const Duration(minutes: 2),
            filePath: (await File(
              p.join(directory.path, '$index.wav'),
            ).writeAsBytes([0])).path,
          ),
        ),
    ];
    await database.upsertTracks(tracks);
    client = Open115Client();
    auth = AuthSession(tokenStore: InMemoryTokenStore(), client: client);
    repository = _HistoryRepository(
      database: database,
      gateway: Open115Gateway(authSession: auth, client: client),
    );
    engine = _Engine();
    media = _MediaSession();
    playback = PlaybackCoordinator(
      engine: engine,
      cloudGateway: Open115Gateway(authSession: auth, client: client),
      repository: repository,
      preferences: preferences,
      mediaSession: media,
      random: Random(7),
    );
  });

  tearDown(() async {
    repository.releaseHistory();
    engine.releaseCancellation();
    await playback.close();
    await engine.dispose();
    auth.dispose();
    client.dispose();
    await database.close();
    await directory.delete(recursive: true);
  });

  test('keeping the current track filters once without load, seek, pause or position loss', () async {
    await playback.playQueue(tracks, startIndex: 2);
    engine.position(const Duration(seconds: 37));
    await playback.flushSession();
    final before = engine.counts;
    final oldQueueUpdates = media.queues.length;

    final removing = playback.removeTracksFromQueue([
      tracks[0].id,
      tracks[1].id,
      tracks[4].id,
    ]);
    expect(playback.queue.map((track) => track.id), [
      tracks[2].id,
      tracks[3].id,
    ]);
    expect(playback.currentTrack?.id, tracks[2].id);
    await removing;

    expect(engine.counts, before);
    expect(playback.position, const Duration(seconds: 37));
    expect(playback.isPlaying, isTrue);
    expect(playback.queueIndex, 0);
    expect(media.queues.length, oldQueueUpdates + 1);
    expect(media.queues.last, [tracks[2].id, tracks[3].id]);
    expect(media.currentIndex, 0);
    expect(media.metadata?.id, tracks[2].id);
    expect(preferences.playbackSession?.queueIds, [tracks[2].id, tracks[3].id]);
    expect(preferences.playbackSession?.position.inSeconds, 37);
  });

  test('removing the playing selection loads only the first surviving track after its original position', () async {
    await playback.playQueue(tracks, startIndex: 1);
    final beforeLoads = engine.loads.length;
    final beforePlays = engine.plays;
    final removed = {tracks[0].id, tracks[1].id, tracks[2].id};
    await repository.removeImportedLocalTracks(removed);

    await playback.removeTracksFromQueue(removed);
    await playback.flushSession();

    expect(playback.queue.map((track) => track.id), [
      tracks[3].id,
      tracks[4].id,
    ]);
    expect(playback.currentTrack?.id, tracks[3].id);
    expect(engine.loads.skip(beforeLoads).map((source) => source.trackId), [
      tracks[3].id,
    ]);
    expect(engine.plays, beforePlays + 1);
    expect(playback.isPlaying, isTrue);
    expect(playback.position, Duration.zero);
    expect(media.metadata?.id, tracks[3].id);
    expect(preferences.playbackSession?.currentIndex, 0);
    expect(
      (await database.getRecentHistory()).any(
        (entry) => removed.contains(entry.trackId),
      ),
      isFalse,
    );
  });

  test(
    'a removed paused tail selects the last survivor without resuming',
    () async {
      await playback.playQueue(tracks, startIndex: 4);
      await playback.pause();
      final plays = engine.plays;
      final beforeLoads = engine.loads.length;

      await playback.removeTracksFromQueue([
        tracks[2].id,
        tracks[3].id,
        tracks[4].id,
      ]);

      expect(playback.currentTrack?.id, tracks[1].id);
      expect(playback.queueIndex, 1);
      expect(engine.loads.skip(beforeLoads).map((source) => source.trackId), [
        tracks[1].id,
      ]);
      expect(engine.plays, plays);
      expect(playback.status, PlaybackStatus.paused);
      expect(preferences.playbackSession?.queueIds, [
        tracks[0].id,
        tracks[1].id,
      ]);
    },
  );

  test('removing every queued track stops once and clears system metadata and durable session', () async {
    await playback.playQueue(tracks);
    await playback.flushSession();
    final loads = engine.loads.length;
    final stops = engine.stops;
    await repository.removeImportedLocalTracks(tracks.map((track) => track.id));

    await playback.removeTracksFromQueue(tracks.map((track) => track.id));
    engine.emit(
      PlaybackState(status: PlaybackStatus.playing, trackId: tracks.first.id),
    );
    await playback.flushSession();

    expect(playback.queue, isEmpty);
    expect(playback.queueIndex, -1);
    expect(playback.status, PlaybackStatus.idle);
    expect(engine.stops, stops + 1);
    expect(engine.loads, hasLength(loads));
    expect(media.queues.last, isEmpty);
    expect(media.metadata, isNull);
    expect(preferences.playbackSession, isNull);
    expect(await database.getRecentHistory(), isEmpty);
  });

  test('removing neighbors of a restored paused selection leaves the file unopened and its exact position intact', () async {
    await preferences.setPlaybackSession(
      PlaybackSessionSnapshot(
        queueIds: tracks.map((track) => track.id).toList(),
        currentIndex: 2,
        position: const Duration(seconds: 46),
      ),
    );
    await playback.restoreSession(availableTracks: tracks);

    await playback.removeTracksFromQueue([
      tracks[0].id,
      tracks[1].id,
      tracks[4].id,
    ]);

    expect(playback.currentTrack?.id, tracks[2].id);
    expect(playback.position.inSeconds, 46);
    expect(playback.status, PlaybackStatus.paused);
    expect(engine.loads, isEmpty);
    expect(engine.plays, 0);
    expect(preferences.playbackSession?.position.inSeconds, 46);
  });

  test('all occurrences of selected IDs disappear without loading a removed intermediate track', () async {
    await playback.playQueue([
      tracks[0],
      tracks[1],
      tracks[1],
      tracks[2],
      tracks[3],
    ], startIndex: 1);
    final beforeLoads = engine.loads.length;

    await playback.removeTracksFromQueue([
      tracks[1].id,
      tracks[2].id,
      tracks[1].id,
    ]);

    expect(playback.queue.map((track) => track.id), [
      tracks[0].id,
      tracks[3].id,
    ]);
    expect(playback.currentTrack?.id, tracks[3].id);
    expect(engine.loads.skip(beforeLoads).map((source) => source.trackId), [
      tracks[3].id,
    ]);
  });

  test(
    'keeping a duplicate occurrence preserves its own queue index',
    () async {
      await playback.playQueue([
        tracks[0],
        tracks[1],
        tracks[0],
        tracks[2],
      ], startIndex: 2);
      engine.position(const Duration(seconds: 17));
      final before = engine.counts;

      await playback.removeTracksFromQueue([tracks[1].id]);

      expect(playback.queueIndex, 1);
      expect(playback.currentTrack?.id, tracks[0].id);
      expect(playback.position.inSeconds, 17);
      expect(engine.counts, before);
    },
  );

  test(
    'empty and unknown IDs do not publish a queue or control audio',
    () async {
      await playback.playQueue(tracks);
      await playback.flushSession();
      final before = engine.counts;
      final updates = media.queues.length;

      await playback.removeTracksFromQueue([]);
      await playback.removeTracksFromQueue(['local:not-in-queue']);

      expect(playback.queue, tracks);
      expect(engine.counts, before);
      expect(media.queues.length, updates);
    },
  );

  test('next-up priorities, shuffle bag and actual shuffle history cannot return removed IDs', () async {
    while (playback.mode != PlaybackMode.shuffle) {
      await playback.cyclePlaybackMode();
    }
    await playback.playQueue(tracks);
    playback.playNext(tracks[1]);
    playback.playNext(tracks[2]);
    await playback.removeTracksFromQueue([tracks[1].id, tracks[2].id]);
    final visited = <String>{playback.currentTrack!.id};
    for (var step = 0; step < 2; step++) {
      await playback.next();
      visited.add(playback.currentTrack!.id);
    }
    expect(visited, {tracks[0].id, tracks[3].id, tracks[4].id});
    final previous = playback.queue
        .where((track) => track.id != playback.currentTrack?.id)
        .first
        .id;
    await playback.removeTracksFromQueue([previous]);
    await playback.previous();
    expect(playback.currentTrack?.id, isNot(previous));
    expect(playback.queue.map((track) => track.id), isNot(contains(previous)));
  });

  test('a removed native candidate is revoked before cleanup completes and replacement preparation uses survivors', () async {
    engine.nativeEnabled = true;
    await playback.playQueue(tracks);
    engine.position(const Duration(seconds: 110));
    await until(() => engine.prepared != null);
    final oldPlan = engine.prepared!;
    await Future<void>.delayed(Duration.zero);
    final loads = engine.loads.length;
    engine.cancelGate = Completer<void>();

    final removing = playback.removeTracksFromQueue([
      tracks[1].id,
      tracks[2].id,
    ]);
    expect(engine.prepared, isNull);
    expect(playback.currentTrack?.id, tracks[0].id);
    expect(
      playback.queue.map((track) => track.id),
      isNot(contains(tracks[1].id)),
    );
    engine.releaseCancellation();
    await removing;
    await until(() => engine.prepared?.toOccurrence.trackId == tracks[3].id);

    expect(engine.prepared?.planToken, isNot(same(oldPlan.planToken)));
    expect(engine.loads, hasLength(loads));
    expect(playback.position.inSeconds, 110);
    expect(playback.isPlaying, isTrue);
  });

  test('a synchronous native boundary during cancellation preserves the actual surviving current track', () async {
    engine.nativeEnabled = true;
    await playback.playQueue(tracks);
    engine.position(const Duration(seconds: 110));
    await until(() => engine.prepared != null);
    await Future<void>.delayed(Duration.zero);
    engine.commitOnCancel = true;
    final loads = engine.loads.length;

    await playback.removeTracksFromQueue([tracks[2].id, tracks[3].id]);

    expect(playback.currentTrack?.id, tracks[1].id);
    expect(playback.isPlaying, isTrue);
    expect(engine.loads, hasLength(loads));
    expect(media.metadata?.id, tracks[1].id);
  });

  test('queued history and old engine states cannot recreate an already deleted current track', () async {
    repository.holdFirstHistory = true;
    await playback.playQueue(tracks);
    await repository.historyStarted.future;
    await playback.pause();
    await repository.removeImportedLocalTracks([tracks[0].id]);
    final removing = playback.removeTracksFromQueue([tracks[0].id]);
    await until(() => engine.loads.length == 2);
    engine.emit(
      PlaybackState(
        status: PlaybackStatus.playing,
        trackId: tracks[0].id,
        position: const Duration(seconds: 99),
      ),
    );
    repository.releaseHistory();
    await removing;
    await playback.flushSession();

    expect(
      repository.historyCalls.where((id) => id == tracks[0].id),
      hasLength(1),
    );
    expect(await database.getTrackById(tracks[0].id), isNull);
    expect(
      (await database.getRecentHistory()).any(
        (entry) => entry.trackId == tracks[0].id,
      ),
      isFalse,
    );
    expect(playback.currentTrack?.id, tracks[1].id);
    expect(playback.status, PlaybackStatus.paused);
  });

  test('late crossfade outgoing history is discarded, while an explicitly reimported occurrence records new history', () async {
    engine.nativeEnabled = true;
    await playback.playQueue(tracks);
    engine.position(const Duration(seconds: 110));
    await until(() => engine.prepared != null);
    await Future<void>.delayed(Duration.zero);
    final outgoing = engine.prepared!.fromOccurrence;
    engine.commit(crossfade: true);
    await playback.flushSession();
    await repository.removeImportedLocalTracks([tracks[0].id]);
    await playback.removeTracksFromQueue([tracks[0].id]);
    final calls = repository.historyCalls
        .where((id) => id == tracks[0].id)
        .length;

    engine.endOutgoing(outgoing, const Duration(seconds: 119));
    await playback.flushSession();
    expect(
      repository.historyCalls.where((id) => id == tracks[0].id),
      hasLength(calls),
    );
    expect(
      (await database.getRecentHistory()).any(
        (entry) => entry.trackId == tracks[0].id,
      ),
      isFalse,
    );

    await database.upsertTracks([tracks[0]]);
    playback.addToQueue(tracks[0]);
    await playback.playTrack(tracks[0]);
    engine.position(const Duration(seconds: 5));
    engine.endOutgoing(outgoing, const Duration(seconds: 118));
    await playback.pause();
    await playback.flushSession();

    expect(await database.getLastPositionMs(tracks[0].id), 5000);
    expect(
      (await database.getRecentHistory())
          .singleWhere((entry) => entry.trackId == tracks[0].id)
          .playCount,
      1,
    );
  });

  test('recordHistory true retains normal queue-edit history for the removed selection', () async {
    await playback.playQueue(tracks);
    engine.position(const Duration(seconds: 37));
    await playback.pause();
    await playback.flushSession();

    await playback.removeTracksFromQueue([tracks[0].id], recordHistory: true);
    await playback.flushSession();

    expect(await database.getLastPositionMs(tracks[0].id), 37000);
    expect(playback.currentTrack?.id, tracks[1].id);
    expect(playback.status, PlaybackStatus.paused);
  });
}

class _HistoryRepository extends TuneberthLibraryRepository {
  _HistoryRepository({required super.database, required Open115Gateway gateway})
    : super(
        cloudGateway: gateway,
        localScanner: LocalLibraryScanner(
          metadataReader: LocalMetadataReader(),
        ),
      );

  final historyCalls = <String>[];
  bool holdFirstHistory = false;
  final historyStarted = Completer<void>();
  final historyGate = Completer<void>();

  void releaseHistory() {
    if (!historyGate.isCompleted) historyGate.complete();
  }

  @override
  Future<void> recordPlayback(
    String trackId, {
    int positionMs = 0,
    bool incrementPlayCount = false,
  }) async {
    historyCalls.add(trackId);
    if (holdFirstHistory && !historyStarted.isCompleted) {
      historyStarted.complete();
      await historyGate.future;
    }
    await super.recordPlayback(
      trackId,
      positionMs: positionMs,
      incrementPlayCount: incrementPlayCount,
    );
  }
}

class _MediaSession implements SystemMediaSession {
  final queues = <List<String>>[];
  MusicTrack? metadata;
  int currentIndex = -1;

  @override
  void bindControls(SystemMediaControls controls) {}
  @override
  Future<void> updateMetadata(MusicTrack? track) async => metadata = track;
  @override
  Future<void> updateQueueMetadata(
    List<MusicTrack> tracks,
    int currentIndex,
  ) async {
    queues.add(tracks.map((track) => track.id).toList());
    this.currentIndex = currentIndex;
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

class _Engine
    implements PlaybackEngine, SuccessorPlaybackControl, CrossfadeControl {
  final statesController = StreamController<PlaybackState>.broadcast(
    sync: true,
  );
  final transitionsController = StreamController<PlaybackTransition>.broadcast(
    sync: true,
  );
  final outgoingController = StreamController<OutgoingPlaybackEnded>.broadcast(
    sync: true,
  );
  final loads = <PlaybackSource>[];
  PlaybackState state = const PlaybackState(status: PlaybackStatus.idle);
  PlaybackOccurrence? occurrence;
  SuccessorPlan? prepared;
  Completer<void>? cancelGate;
  bool nativeEnabled = false;
  bool commitOnCancel = false;
  int plays = 0;
  int pauses = 0;
  int seeks = 0;
  int stops = 0;
  int cancellations = 0;
  (int, int, int, int, int) get counts =>
      (loads.length, plays, pauses, seeks, stops);

  void emit(PlaybackState value) {
    state = value.copyWith(occurrenceToken: occurrence?.token);
    statesController.add(state);
  }

  void position(Duration value) => emit(state.copyWith(position: value));
  void releaseCancellation() {
    if (cancelGate case final gate?) {
      if (!gate.isCompleted) gate.complete();
    }
  }

  void commit({bool crossfade = false}) {
    final plan = prepared!;
    prepared = null;
    occurrence = plan.toOccurrence;
    transitionsController.add(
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

  void endOutgoing(PlaybackOccurrence outgoing, Duration position) =>
      outgoingController.add(
        OutgoingPlaybackEnded(
          occurrence: outgoing,
          finalPosition: position,
          completed: false,
        ),
      );

  @override
  Stream<PlaybackState> get states => statesController.stream;
  @override
  SuccessorCapability get successorCapability =>
      SuccessorCapability(nativeAvailable: nativeEnabled);
  @override
  PlaybackOccurrence? get currentOccurrence => occurrence;
  @override
  Stream<PlaybackTransition> get transitions => transitionsController.stream;
  @override
  Future<PreparedSuccessor> prepareNext(SuccessorPlan plan) async {
    prepared = plan;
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
      outgoingController.stream;
  @override
  Future<void> setCrossfadeSettings(CrossfadeSettings settings) async =>
      crossfadeSettings = settings;
  @override
  Future<void> finishOutgoingPlayback() async {}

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
        duration: const Duration(minutes: 2),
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
  Future<void> seek(Duration position) async {
    seeks++;
    emit(state.copyWith(position: position));
  }

  @override
  Future<void> stop() async {
    stops++;
    occurrence = null;
    emit(const PlaybackState(status: PlaybackStatus.idle));
  }

  @override
  Future<void> setVolume(double volume) async {}
  @override
  Future<void> setMuted(bool muted) async {}
  @override
  Future<List<AudioOutputDeviceInfo>> listAudioDevices() async => [];
  @override
  Future<void> setAudioDevice(String deviceId) async {}
  @override
  Future<void> dispose() async {
    await statesController.close();
    await transitionsController.close();
    await outgoingController.close();
  }
}
