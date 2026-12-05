import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:tuneberth/core/auth/auth_session.dart';
import 'package:tuneberth/core/auth/token_store.dart';
import 'package:tuneberth/core/network/open115_client.dart';
import 'package:tuneberth/core/network/open115_gateway.dart';
import 'package:tuneberth/core/storage/music_database.dart';
import 'package:tuneberth/features/library/data/local_audio_file_import.dart';
import 'package:tuneberth/features/library/data/local_library_scanner.dart';
import 'package:tuneberth/features/library/data/local_metadata_reader.dart';
import 'package:tuneberth/features/library/data/tuneberth_library_repository.dart';
import 'package:tuneberth/features/library/domain/music_playlist.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/playback/domain/crossfade_control.dart';
import 'package:tuneberth/features/playback/domain/playback_engine.dart';
import 'package:tuneberth/features/playback/domain/playback_source.dart';
import 'package:tuneberth/features/playback/domain/playback_transition.dart';
import 'package:tuneberth/features/playback/presentation/playback_coordinator.dart';

class _Gate {
  final entered = Completer<void>();
  final _released = Completer<void>();

  Future<void> hold() {
    if (!entered.isCompleted) entered.complete();
    return _released.future;
  }

  void open() {
    if (!_released.isCompleted) _released.complete();
  }
}

class _Gateway extends Open115Gateway {
  _Gateway(AuthSession auth, Open115Client client)
    : super(authSession: auth, client: client);

  int refreshes = 0;

  @override
  Future<PlaybackSource> resolvePlayback(
    String trackId, {
    String? pickCode,
    bool forceRefresh = false,
  }) async {
    if (forceRefresh) refreshes++;
    return PlaybackSource(
      trackId: trackId,
      uri: Uri.parse('https://history-fixture.invalid/audio'),
    );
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

  final operations = <String>[];
  final _gates = <_Gate>[];
  _Gate? nextRecord;
  _Gate? nextRemoval;
  _Gate? nextClear;
  bool failRemoval = false;
  bool failClear = false;

  Future<void> _hold(_Gate? gate) async {
    if (gate == null) return;
    _gates.add(gate);
    await gate.hold();
  }

  void releaseAll() {
    nextRecord?.open();
    nextRemoval?.open();
    nextClear?.open();
    for (final gate in _gates) {
      gate.open();
    }
  }

  @override
  Future<void> recordPlayback(
    String trackId, {
    int positionMs = 0,
    bool incrementPlayCount = false,
  }) async {
    operations.add('record:$trackId:$positionMs:$incrementPlayCount');
    final gate = nextRecord;
    nextRecord = null;
    await _hold(gate);
    await super.recordPlayback(
      trackId,
      positionMs: positionMs,
      incrementPlayCount: incrementPlayCount,
    );
  }

  @override
  Future<void> removeHistory(String trackId) async {
    operations.add('remove:$trackId');
    final gate = nextRemoval;
    nextRemoval = null;
    await _hold(gate);
    if (failRemoval) {
      failRemoval = false;
      throw StateError('private database path and access_token fixture');
    }
    await super.removeHistory(trackId);
  }

  @override
  Future<void> clearHistory() async {
    operations.add('clear');
    final gate = nextClear;
    nextClear = null;
    await _hold(gate);
    if (failClear) {
      failClear = false;
      throw StateError('private database path and access_token fixture');
    }
    await super.clearHistory();
  }
}

class _Engine
    implements PlaybackEngine, SuccessorPlaybackControl, CrossfadeControl {
  final _states = StreamController<PlaybackState>.broadcast(sync: true);
  final _transitions = StreamController<PlaybackTransition>.broadcast(
    sync: true,
  );
  final _outgoing = StreamController<OutgoingPlaybackEnded>.broadcast(
    sync: true,
  );
  final loads = <PlaybackSource>[];
  PlaybackState state = const PlaybackState(status: PlaybackStatus.idle);
  PlaybackOccurrence? occurrence;
  SuccessorPlan? prepared;
  OutgoingPlaybackEnded? endOnFinish;
  bool nativeEnabled = false;
  bool emitPlaying = true;
  int plays = 0;
  int pauses = 0;
  int seeks = 0;
  int stops = 0;
  int cancellations = 0;

  (int, int, int, int, int, int) get counts =>
      (loads.length, plays, pauses, seeks, stops, cancellations);

  void emit(PlaybackState value) {
    state = value.copyWith(occurrenceToken: occurrence?.token);
    _states.add(state);
  }

  void position(int seconds) =>
      emit(state.copyWith(position: Duration(seconds: seconds)));

  void commit() {
    final plan = prepared!;
    prepared = null;
    occurrence = plan.toOccurrence;
    _transitions.add(
      PlaybackTransition(
        planToken: plan.planToken,
        fromOccurrence: plan.fromOccurrence,
        toOccurrence: plan.toOccurrence,
        incomingPosition: Duration.zero,
        outgoingFinalPosition: state.position,
        reason: PlaybackTransitionReason.crossfadeIdentityCommit,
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

  void endOutgoing(PlaybackOccurrence value, int seconds) => _outgoing.add(
    OutgoingPlaybackEnded(
      occurrence: value,
      finalPosition: Duration(seconds: seconds),
      completed: false,
    ),
  );

  @override
  Stream<PlaybackState> get states => _states.stream;
  @override
  SuccessorCapability get successorCapability =>
      SuccessorCapability(nativeAvailable: nativeEnabled);
  @override
  PlaybackOccurrence? get currentOccurrence => occurrence;
  @override
  Stream<PlaybackTransition> get transitions => _transitions.stream;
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
    if (token == null || identical(token, prepared?.planToken)) prepared = null;
  }

  @override
  CrossfadeSettings crossfadeSettings = const CrossfadeSettings();
  @override
  CrossfadeCapability get crossfadeCapability =>
      const CrossfadeCapability(available: true);
  @override
  Duration get successorPreparationLeadTime => const Duration(seconds: 15);
  @override
  Stream<OutgoingPlaybackEnded> get outgoingPlaybackEnded => _outgoing.stream;
  @override
  Future<void> setCrossfadeSettings(CrossfadeSettings settings) async =>
      crossfadeSettings = settings;
  @override
  Future<void> finishOutgoingPlayback() async {
    final ended = endOnFinish;
    endOnFinish = null;
    if (ended != null) _outgoing.add(ended);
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
        duration: const Duration(minutes: 2),
      ),
    );
  }

  @override
  Future<void> play() async {
    plays++;
    if (emitPlaying) emit(state.copyWith(status: PlaybackStatus.playing));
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
    await _states.close();
    await _transitions.close();
    await _outgoing.close();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory directory;
  late MusicDatabase database;
  late Open115Client client;
  late AuthSession auth;
  late _Gateway gateway;
  late _Repository repository;
  late _Engine engine;
  late PlaybackCoordinator playback;
  late List<MusicTrack> tracks;

  Future<void> until(bool Function() predicate) async {
    for (var attempt = 0; attempt < 200 && !predicate(); attempt++) {
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
    expect(predicate(), isTrue, reason: 'Controlled playback did not complete');
  }

  Future<List<PlayHistoryEntry>> history() =>
      database.getRecentHistory(limit: 1000);

  Future<PlaybackOccurrence> crossfade() async {
    engine.position(110);
    await until(() => engine.prepared != null);
    // prepareNext returns before the coordinator records its accepted plan.
    await Future<void>.delayed(Duration.zero);
    final outgoing = engine.prepared!.fromOccurrence;
    engine.commit();
    await playback.flushSession();
    return outgoing;
  }

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('tuneberth_history_');
    database = await MusicDatabase.openInMemory();
    tracks = [
      for (var index = 0; index < 3; index++)
        LocalAudioFileImport.standalone(
          MusicTrack(
            id: 'local:history-$index',
            sourceId: 'fixture',
            sourceType: MusicSourceType.local,
            title: 'History track $index',
            duration: const Duration(minutes: 2),
            filePath: (await File(
              p.normalize(p.join(directory.path, '$index.flac')),
            ).writeAsBytes([0])).path,
          ),
        ),
    ];
    await database.upsertTracks(tracks);
    client = Open115Client();
    auth = AuthSession(tokenStore: InMemoryTokenStore(), client: client);
    gateway = _Gateway(auth, client);
    repository = _Repository(database: database, gateway: gateway);
    engine = _Engine();
    playback = PlaybackCoordinator(
      engine: engine,
      cloudGateway: gateway,
      repository: repository,
    );
  });

  tearDown(() async {
    repository.releaseAll();
    await playback.close();
    await engine.dispose();
    gateway.dispose();
    auth.dispose();
    client.dispose();
    await database.close();
    await directory.delete(recursive: true);
  });

  test('database removes exactly one parameterized ID and missing IDs are idempotent', () async {
    final quoted = tracks[0].copyWith(id: "local:' OR 1=1 --");
    await database.upsertTracks([quoted]);
    for (final track in [...tracks, quoted]) {
      await database.recordPlayback(
        track.id,
        positionMs: 17000,
        incrementPlayCount: true,
      );
    }

    await database.removeHistory(quoted.id);
    await database.removeHistory(quoted.id);
    await database.removeHistory('does-not-exist');

    expect(
      (await history()).map((entry) => entry.trackId).toSet(),
      tracks.map((track) => track.id).toSet(),
    );
    expect(await database.getLastPositionMs(quoted.id), 0);
    expect(await database.getTrackById(quoted.id), isNotNull);
  });

  test('repository history mutations preserve library favorites and playlist membership', () async {
    await database.setFavorites([tracks[0].id, tracks[1].id], true);
    final playlist = await database.createPlaylistWithTracks(
      'Preserved',
      tracks.map((track) => track.id).toList(),
    );
    for (final track in tracks) {
      await database.recordPlayback(track.id, incrementPlayCount: true);
    }

    await repository.removeHistory(tracks[0].id);
    expect((await history()).map((entry) => entry.trackId).toSet(), {
      tracks[1].id,
      tracks[2].id,
    });
    await repository.clearHistory();

    expect(await history(), isEmpty);
    expect(
      (await database.getAllTracks()).map((track) => track.id).toSet(),
      tracks.map((track) => track.id).toSet(),
    );
    expect(await database.getFavoriteIds(), {tracks[0].id, tracks[1].id});
    expect(
      (await database.getPlaylists())
          .singleWhere((item) => item.id == playlist)
          .trackIds,
      tracks.map((track) => track.id).toList(),
    );
    await repository.recordPlayback(
      tracks[0].id,
      positionMs: 3000,
      incrementPlayCount: true,
    );
    final fresh = (await history()).single;
    expect(fresh.playCount, 1);
    expect(fresh.lastPositionMs, 3000);
  });

  test(
    'clear removes every history row rather than only the most recent 100',
    () async {
      final many = [
        for (var i = 0; i < 127; i++) tracks[0].copyWith(id: 'history:$i'),
      ];
      await database.upsertTracks(many);
      for (final track in many) {
        await database.recordPlayback(track.id, incrementPlayCount: true);
      }
      expect(await playback.recentHistory(), hasLength(100));
      expect(await history(), hasLength(127));

      await playback.clearHistory();

      expect(await history(), isEmpty);
      expect(await playback.recentHistory(), isEmpty);
      expect(await database.getAllTracks(), hasLength(130));
    },
  );

  test('removing the current history leaves audio queue and exact position untouched', () async {
    await playback.playQueue(tracks);
    engine.position(37);
    await playback.flushSession();
    final before = engine.counts;
    final queue = playback.queue;

    await playback.removeHistory(tracks[0].id);

    expect(engine.counts, before);
    expect(playback.queue, queue);
    expect(playback.queueIndex, 0);
    expect(playback.isPlaying, isTrue);
    expect(playback.position.inSeconds, 37);
    await playback.pause();
    await playback.play();
    await playback.seek(const Duration(seconds: 44));
    await playback.flushSession();
    await playback.close();
    expect(await history(), isEmpty);
  });

  test(
    'removing another history entry does not suppress the current occurrence',
    () async {
      await database.recordPlayback(tracks[1].id, incrementPlayCount: true);
      await playback.playQueue(tracks);
      await playback.removeHistory(tracks[1].id);
      engine.position(12);
      await playback.pause();
      await playback.flushSession();

      final remaining = (await history()).single;
      expect(remaining.trackId, tracks[0].id);
      expect(remaining.lastPositionMs, 12000);
      expect(remaining.playCount, 1);
    },
  );

  for (final clear in [false, true]) {
    test(
      '${clear ? 'clear' : 'remove'} drains in-flight and queued old positions before its DELETE barrier',
      () async {
        final recording = _Gate();
        repository.nextRecord = recording;
        await playback.playQueue(tracks);
        await recording.entered.future;
        await playback.seek(const Duration(seconds: 18));
        final deleting = clear
            ? playback.clearHistory()
            : playback.removeHistory(tracks[0].id);
        await playback.pause();
        var deleted = false;
        final waiting = deleting.then((_) => deleted = true);
        await Future<void>.delayed(Duration.zero);
        expect(deleted, isFalse);
        expect(
          repository.operations.where(
            (operation) =>
                operation == 'clear' || operation.startsWith('remove:'),
          ),
          isEmpty,
        );

        recording.open();
        await waiting;
        await playback.flushSession();
        await playback.close();

        expect(await history(), isEmpty);
        final deletion = clear ? 'clear' : 'remove:${tracks[0].id}';
        expect(repository.operations.last, deletion);
        expect(
          repository.operations.where(
            (operation) => operation.startsWith('record:'),
          ),
          hasLength(2),
        );
      },
    );
  }

  test('explicitly replaying the same ID during DELETE records a fresh occurrence afterward', () async {
    await playback.playQueue(tracks);
    await playback.flushSession();
    final gate = _Gate();
    repository.nextRemoval = gate;
    final deleting = playback.removeHistory(tracks[0].id);
    await gate.entered.future;

    await playback.playTrack(tracks[0]);
    engine.position(6);
    await playback.pause();
    gate.open();
    await deleting;
    await playback.flushSession();

    final fresh = (await history()).single;
    expect(fresh.trackId, tracks[0].id);
    expect(fresh.playCount, 1);
    expect(fresh.lastPositionMs, 6000);
  });

  for (final clear in [false, true]) {
    test(
      'failed ${clear ? 'clear' : 'remove'} propagates a safe error and permits continued recording and retry',
      () async {
        final recording = _Gate();
        repository.nextRecord = recording;
        await playback.playQueue(tracks);
        await recording.entered.future;
        repository.failRemoval = !clear;
        repository.failClear = clear;
        final deleting = clear
            ? playback.clearHistory()
            : playback.removeHistory(tracks[0].id);
        final failure = expectLater(
          deleting,
          throwsA(
            isA<StateError>().having(
              (error) => error.message,
              'message',
              clear ? '清空播放历史失败，请重试' : '删除播放历史失败，请重试',
            ),
          ),
        );
        recording.open();
        await failure;
        expect((await history()).single.playCount, 1);

        engine.position(21);
        await playback.pause();
        await playback.flushSession();
        expect((await history()).single.lastPositionMs, 21000);
        if (clear) {
          await playback.clearHistory();
        } else {
          await playback.removeHistory(tracks[0].id);
        }
        await playback.flushSession();
        expect(await history(), isEmpty);
      },
    );
  }

  test('failure before the first playing event does not lose the occurrence play count', () async {
    engine.emitPlaying = false;
    await playback.playQueue(tracks);
    final gate = _Gate();
    repository.nextClear = gate;
    repository.failClear = true;
    final failure = expectLater(
      playback.clearHistory(),
      throwsA(isA<StateError>()),
    );
    await gate.entered.future;
    engine.emit(engine.state.copyWith(status: PlaybackStatus.playing));
    gate.open();
    await failure;
    engine.emit(engine.state.copyWith(status: PlaybackStatus.playing));
    await playback.flushSession();

    expect((await history()).single.playCount, 1);
  });

  test(
    'a failed removal cannot lift a later successful clear suppression',
    () async {
      await playback.playQueue(tracks);
      await playback.flushSession();
      repository.failRemoval = true;
      final failure = expectLater(
        playback.removeHistory(tracks[0].id),
        throwsA(isA<StateError>()),
      );
      final clearing = playback.clearHistory();
      await failure;
      await clearing;
      engine.position(29);
      await playback.pause();
      await playback.flushSession();

      expect(await history(), isEmpty);
    },
  );

  test('two overlapping failures release only their own suppression and do not poison the history tail', () async {
    await playback.playQueue(tracks);
    await playback.flushSession();
    repository.failRemoval = true;
    repository.failClear = true;
    final first = expectLater(
      playback.removeHistory(tracks[0].id),
      throwsA(isA<StateError>()),
    );
    final second = expectLater(
      playback.clearHistory(),
      throwsA(isA<StateError>()),
    );
    await Future.wait([first, second]);
    await playback.seek(const Duration(seconds: 32));
    await playback.flushSession();

    expect((await history()).single.lastPositionMs, 32000);
    expect((await history()).single.playCount, 1);
  });

  test(
    'a later failed clear cannot undo an already committed removal suppression',
    () async {
      await playback.playQueue(tracks);
      await playback.flushSession();
      await playback.removeHistory(tracks[0].id);
      repository.failClear = true;

      await expectLater(playback.clearHistory(), throwsA(isA<StateError>()));
      await playback.seek(const Duration(seconds: 16));
      await playback.pause();
      await playback.flushSession();

      expect(await history(), isEmpty);
    },
  );

  test('deleting outgoing history discards its late tail while the incoming occurrence records normally', () async {
    engine.nativeEnabled = true;
    await playback.playQueue(tracks);
    final outgoing = await crossfade();
    final before = engine.counts;
    await playback.removeHistory(tracks[0].id);
    expect(engine.counts, before);
    engine.endOutgoing(outgoing, 119);
    engine.position(8);
    await playback.pause();
    await playback.flushSession();

    final remaining = (await history()).single;
    expect(remaining.trackId, tracks[1].id);
    expect(remaining.lastPositionMs, 8000);
    expect(playback.currentTrack?.id, tracks[1].id);
  });

  test(
    'clear suppresses current and outgoing finalization including close flush',
    () async {
      engine.nativeEnabled = true;
      await playback.playQueue(tracks);
      final outgoing = await crossfade();
      await playback.clearHistory();
      engine.position(10);
      engine.endOnFinish = OutgoingPlaybackEnded(
        occurrence: outgoing,
        finalPosition: const Duration(seconds: 119),
        completed: false,
      );

      await playback.close();

      expect(await history(), isEmpty);
    },
  );

  test('a new repeat-one occurrence records after removal and an old tail cannot overwrite it', () async {
    engine.nativeEnabled = true;
    await playback.cyclePlaybackMode();
    expect(playback.mode, PlaybackMode.repeatOne);
    await playback.playQueue(tracks);
    engine.position(110);
    await until(() => engine.prepared != null);
    await Future<void>.delayed(Duration.zero);
    final plan = engine.prepared!;
    await playback.removeHistory(tracks[0].id);
    expect(identical(engine.prepared, plan), isTrue);
    engine.commit();
    await playback.seek(const Duration(seconds: 7));
    engine.endOutgoing(plan.fromOccurrence, 119);
    await playback.flushSession();

    final fresh = (await history()).single;
    expect(fresh.trackId, tracks[0].id);
    expect(fresh.playCount, 1);
    expect(fresh.lastPositionMs, 7000);
  });

  test('explicit replay of a removed outgoing ID remains isolated from its old tail', () async {
    engine.nativeEnabled = true;
    await playback.playQueue(tracks);
    final outgoing = await crossfade();
    await playback.removeHistory(tracks[0].id);
    await playback.playTrack(tracks[0]);
    engine.position(5);
    engine.endOutgoing(outgoing, 119);
    await playback.pause();
    await playback.flushSession();

    final fresh = (await history()).singleWhere(
      (entry) => entry.trackId == tracks[0].id,
    );
    expect(fresh.playCount, 1);
    expect(fresh.lastPositionMs, 5000);
  });

  for (final initiallyPlaying in [false, true]) {
    test(
      'automatic cloud recovery preserves removal suppression when initially playing is $initiallyPlaying',
      () async {
        final cloud = tracks[0].copyWith(
          id: '115:history',
          sourceType: MusicSourceType.cloud115,
        );
        await database.upsertTracks([cloud]);
        engine.emitPlaying = initiallyPlaying;
        await playback.playTrack(cloud);
        await playback.removeHistory(cloud.id);
        engine.emitPlaying = true;
        engine.emit(
          engine.state.copyWith(
            status: PlaybackStatus.error,
            errorMessage:
                'HTTP 403 Forbidden https://fixture.invalid/?token=private',
          ),
        );
        await until(() => engine.loads.length == 2 && playback.isPlaying);
        expect(gateway.refreshes, 1);
        await playback.seek(const Duration(seconds: 14));
        await playback.pause();
        await playback.close();

        expect(await history(), isEmpty);
      },
    );
  }

  test(
    'failed deletion releases suppression inherited by an automatic recovery',
    () async {
      final cloud = tracks[0].copyWith(
        id: '115:recovering-history',
        sourceType: MusicSourceType.cloud115,
      );
      await database.upsertTracks([cloud]);
      await playback.playTrack(cloud);
      await playback.flushSession();
      final gate = _Gate();
      repository.nextRemoval = gate;
      repository.failRemoval = true;
      final failure = expectLater(
        playback.removeHistory(cloud.id),
        throwsA(isA<StateError>()),
      );
      await gate.entered.future;
      engine.emit(
        engine.state.copyWith(
          status: PlaybackStatus.error,
          errorMessage: 'HTTP error 403 Forbidden',
        ),
      );
      await until(() => engine.loads.length == 2 && playback.isPlaying);
      gate.open();
      await failure;

      await playback.seek(const Duration(seconds: 16));
      await playback.flushSession();

      final entry = (await history()).single;
      expect(entry.trackId, cloud.id);
      expect(entry.lastPositionMs, 16000);
      expect(entry.playCount, 1);
    },
  );

  test('close immediately after history mutation waits for its database acknowledgement', () async {
    await playback.playQueue(tracks);
    await playback.flushSession();
    final gate = _Gate();
    repository.nextClear = gate;
    final clearing = playback.clearHistory();
    var closed = false;
    final closing = playback.close().then((_) => closed = true);
    await gate.entered.future;
    await Future<void>.delayed(Duration.zero);
    expect(closed, isFalse);
    gate.open();
    await Future.wait([clearing, closing]);

    expect(closed, isTrue);
    expect(await history(), isEmpty);
    await expectLater(
      playback.removeHistory(tracks[0].id),
      throwsA(isA<StateError>()),
    );
    await expectLater(playback.clearHistory(), throwsA(isA<StateError>()));
  });

  test(
    'failed history mutation never lifts committed library-removal guards',
    () async {
      await playback.playQueue(tracks);
      await playback.flushSession();
      await repository.removeImportedLocalTracks([tracks[0].id]);
      await playback.removeTracksFromQueue([tracks[0].id]);
      repository.failRemoval = true;
      await expectLater(
        playback.removeHistory(tracks[0].id),
        throwsA(isA<StateError>()),
      );
      await playback.flushSession();

      expect(await database.getTrackById(tracks[0].id), isNull);
      expect(
        (await history()).any((entry) => entry.trackId == tracks[0].id),
        isFalse,
      );
      expect(playback.currentTrack?.id, tracks[1].id);
    },
  );
}
