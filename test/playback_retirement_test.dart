import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
// Delay the real preference platform acknowledgement and verify its readback.
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:tuneberth/core/lifecycle/runtime_graph_lifecycle.dart';
import 'package:tuneberth/core/network/cloud115_gateway.dart';
import 'package:tuneberth/core/storage/app_preferences.dart';
import 'package:tuneberth/core/storage/music_database.dart';
import 'package:tuneberth/features/library/data/local_library_scanner.dart';
import 'package:tuneberth/features/library/data/local_metadata_reader.dart';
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
    title: 'First',
    duration: Duration(seconds: 30),
  ),
  MusicTrack(
    id: 'cloud:b',
    sourceId: 'b',
    sourceType: MusicSourceType.cloud115,
    title: 'Second',
    duration: Duration(seconds: 30),
  ),
];

final class _Gate {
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

final class _Store extends InMemorySharedPreferencesStore {
  _Store() : super.empty();
  _Gate? gate;
  String? delayedKey;
  String? rejectedKey;
  final writes = <String>[];
  @override
  Future<bool> setValue(String type, String key, Object value) async {
    writes.add(key);
    if (key.endsWith(delayedKey ?? '\u0000')) await gate?.hold();
    if (key.endsWith(rejectedKey ?? '\u0000')) return false;
    return super.setValue(type, key, value);
  }
}

final class _Gateway extends Fake implements Cloud115Gateway {
  _Gate? gate;
  int resolutions = 0;
  @override
  int get sessionEpoch => 0;
  @override
  Future<PlaybackSource> resolvePlayback(
    String id, {
    String? pickCode,
    bool forceRefresh = false,
  }) async {
    resolutions++;
    await gate?.hold();
    return PlaybackSource(
      trackId: id,
      uri: Uri.https('fixture.invalid', '/$id'),
    );
  }
}

final class _Repository extends TuneberthLibraryRepository {
  _Repository(MusicDatabase database, Cloud115Gateway gateway)
    : super(
        database: database,
        cloudGateway: gateway,
        localScanner: LocalLibraryScanner(
          metadataReader: LocalMetadataReader(),
        ),
      );
  _Gate? historyGate;
  Object? historyFailure;
  @override
  Future<void> recordPlayback(
    String id, {
    int positionMs = 0,
    bool incrementPlayCount = false,
  }) async {
    await historyGate?.hold();
    if (historyFailure != null) throw historyFailure!;
    await super.recordPlayback(
      id,
      positionMs: positionMs,
      incrementPlayCount: incrementPlayCount,
    );
  }
}

final class _Engine extends NoopPlaybackEngine
    implements PlaybackRateControl, SuccessorPlaybackControl, CrossfadeControl {
  final stateEvents = StreamController<PlaybackState>.broadcast(sync: true);
  final transitionEvents = StreamController<PlaybackTransition>.broadcast(
    sync: true,
  );
  final outgoingEvents = StreamController<OutgoingPlaybackEnded>.broadcast(
    sync: true,
  );
  final initialized = Completer<void>();
  final settings = <String>[];
  final gates = <String, _Gate>{};
  _Gate? cancelGate;
  _Gate? loadGate;
  _Gate? pauseGate;
  Object? pauseFailure;
  Object? cancellationFailure;
  void Function()? onCancellation;
  int loads = 0;
  int plays = 0;
  int pauses = 0;
  int disposals = 0;
  int preparations = 0;
  int outgoingFinishes = 0;
  PlaybackState state = const PlaybackState(status: PlaybackStatus.idle);
  PlaybackOccurrence? occurrence;
  double actualRate = 1;
  CrossfadeSettings fade = const CrossfadeSettings();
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
  @override
  CrossfadeSettings get crossfadeSettings => fade;
  @override
  CrossfadeCapability get crossfadeCapability =>
      const CrossfadeCapability(available: true);
  @override
  Duration get successorPreparationLeadTime => const Duration(seconds: 15);
  @override
  Stream<OutgoingPlaybackEnded> get outgoingPlaybackEnded =>
      outgoingEvents.stream;
  void emit(PlaybackState value) {
    state = value.copyWith(occurrenceToken: occurrence?.token);
    stateEvents.add(state);
  }

  Future<void> setting(String kind) async {
    settings.add(kind);
    await gates[kind]?.hold();
  }

  @override
  Future<void> setVolume(double value) => setting('volume');
  @override
  Future<void> setMuted(bool value) => setting('mute');
  @override
  Future<void> setPlaybackRate(double value) async {
    await setting('rate');
    actualRate = value;
  }

  @override
  Future<void> setAudioDevice(String id) => setting('device');
  @override
  Future<List<AudioOutputDeviceInfo>> listAudioDevices() async {
    if (!initialized.isCompleted) initialized.complete();
    return const [AudioOutputDeviceInfo(id: 'auto', label: 'System')];
  }

  @override
  Future<void> load(
    PlaybackSource source, {
    Duration position = Duration.zero,
  }) async {
    loads++;
    await loadGate?.hold();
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
    await pauseGate?.hold();
    if (pauseFailure != null) throw pauseFailure!;
    emit(state.copyWith(status: PlaybackStatus.paused));
  }

  @override
  Future<PreparedSuccessor> prepareNext(SuccessorPlan plan) async {
    preparations++;
    return PreparedSuccessor(
      planToken: plan.planToken,
      level: SuccessorPreparationLevel.nativeQueued,
    );
  }

  @override
  Future<void> cancelPreparedNext([Object? planToken]) async {
    onCancellation?.call();
    await cancelGate?.hold();
    if (cancellationFailure != null) throw cancellationFailure!;
  }

  @override
  Future<void> setCrossfadeSettings(CrossfadeSettings settings) async =>
      fade = settings;
  @override
  Future<void> finishOutgoingPlayback() async {
    outgoingFinishes++;
  }

  @override
  Future<void> dispose() async {
    disposals++;
    await stateEvents.close();
    await transitionEvents.close();
    await outgoingEvents.close();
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
  Future<void> updateMetadata(MusicTrack? track) async {
    publications++;
  }

  @override
  Future<void> updateQueueMetadata(List<MusicTrack> tracks, int index) async {
    publications++;
  }

  @override
  Future<void> updatePlaybackState(
    PlaybackState state, {
    bool canGoNext = false,
    bool canGoPrevious = false,
  }) async {
    publications++;
  }

  @override
  Future<void> dispose() async {
    disposals++;
  }
}

final class _Fixture {
  _Fixture(this.preferences, this.store, this.database, this.lifecycle) {
    repository = _Repository(database, gateway);
    playback = PlaybackCoordinator(
      engine: engine,
      cloudGateway: gateway,
      preferences: preferences,
      repository: repository,
      mediaSession: media,
      lifecycle: lifecycle,
    );
  }
  final AppPreferences preferences;
  final _Store store;
  final MusicDatabase database;
  final RuntimeGraphLifecycle lifecycle;
  final engine = _Engine();
  final media = _Media();
  final gateway = _Gateway();
  late final _Repository repository;
  late final PlaybackCoordinator playback;
  final gates = <_Gate>[];
  _Gate gate() {
    final value = _Gate();
    gates.add(value);
    return value;
  }

  void retire() {
    lifecycle.retire();
    playback.beginRetirement();
  }

  Future<void> close({bool expectFailure = false}) async {
    for (final gate in gates) {
      gate.open();
    }
    engine.onCancellation = null;
    try {
      await playback.close();
    } catch (_) {
      if (!expectFailure) rethrow;
    }
    await engine.dispose();
    await database.close();
  }
}

Future<_Fixture> _fixture({
  bool prepared = false,
  bool allowCloseFailure = false,
}) async {
  SharedPreferences.setMockInitialValues({});
  final store = _Store();
  SharedPreferencesStorePlatform.instance = store;
  final preferences = await AppPreferences.load();
  final database = await MusicDatabase.openInMemory();
  await database.upsertTracks(_tracks);
  final f = _Fixture(
    preferences,
    store,
    database,
    prepared
        ? RuntimeGraphLifecycle.preparing()
        : RuntimeGraphLifecycle.active(),
  );
  addTearDown(() => f.close(expectFailure: allowCloseFailure));
  await f.engine.initialized.future;
  store.writes.clear();
  f.engine.settings.clear();
  return f;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (final kind in ['volume', 'mute', 'rate', 'device']) {
    test(
      'retirement drains accepted $kind native ACK and real preference readback without disposing audio',
      () async {
        final f = await _fixture();
        final native = f.gate();
        final storage = f.gate();
        final key = switch (kind) {
          'volume' => 'tuneberth.playback.volume',
          'mute' => 'tuneberth.playback.muted',
          'rate' => 'tuneberth.playback.rate',
          _ => 'tuneberth.playback.audio_device',
        };
        f.engine.gates[kind] = native;
        f.store
          ..delayedKey = key
          ..gate = storage;
        final setting = switch (kind) {
          'volume' => f.playback.setVolume(.31),
          'mute' => f.playback.toggleMute(),
          'rate' => f.playback.setPlaybackRate(1.75),
          _ => f.playback.setAudioDevice('auto'),
        };
        await native.entered.future;
        f.retire();
        final settingsBefore = List<String>.of(f.engine.settings);
        await expectLater(f.playback.setVolume(.8), throwsStateError);
        await expectLater(f.media.controls.play(), throwsStateError);
        expect(() => f.playback.addToQueue(_tracks[1]), throwsStateError);
        expect(f.engine.settings, settingsBefore);
        var drained = false;
        final drain = f.playback.drainForRetirement().then(
          (_) => drained = true,
        );
        expect(
          identical(
            f.playback.drainForRetirement(),
            f.playback.drainForRetirement(),
          ),
          isTrue,
        );
        await Future<void>.value();
        expect(drained, isFalse);
        native.open();
        await storage.entered.future;
        expect(drained, isFalse);
        expect(f.media.disposals + f.engine.disposals, 0);
        storage.open();
        await setting;
        await drain;
        final raw = await SharedPreferences.getInstance();
        await raw.reload();
        expect(raw.get(key), switch (kind) {
          'volume' => .31,
          'mute' => true,
          'rate' => 1.75,
          _ => 'auto',
        });
        expect(f.media.disposals + f.engine.disposals, 0);
        final writes = List<String>.of(f.store.writes);
        await f.playback.close();
        expect(
          f.store.writes,
          writes,
          reason: 'retired close must not overwrite post-drain state',
        );
        expect(f.media.disposals, 1);
      },
    );
  }

  test('final playback history and microsecond session are acknowledged before drain returns', () async {
    final f = await _fixture();
    await f.playback.playQueue(_tracks);
    await f.playback.flushSession();
    f.engine.emit(
      f.engine.state.copyWith(position: const Duration(microseconds: 12345678)),
    );
    final history = f.gate();
    final storage = f.gate();
    f.repository.historyGate = history;
    f.store
      ..delayedKey = 'tuneberth.playback.session'
      ..gate = storage;
    f.retire();
    var drained = false;
    final drain = f.playback.drainForRetirement().then((_) => drained = true);
    await history.entered.future;
    await storage.entered.future;
    expect(drained, isFalse);
    expect(f.engine.disposals + f.media.disposals, 0);
    storage.open();
    await Future<void>.value();
    expect(drained, isFalse);
    history.open();
    await drain;
    expect(f.playback.status, PlaybackStatus.paused);
    final entries = await f.database.getRecentHistory();
    expect(entries.single.playCount, 1);
    expect(entries.single.lastPositionMs, 12345);
    final raw = await SharedPreferences.getInstance();
    await raw.reload();
    final decoded = PlaybackSessionSnapshot.tryDecode(
      raw.getString('tuneberth.playback.session'),
    )!;
    expect(decoded.position.inMicroseconds, 12345678);
    expect(decoded.queueIds, ['cloud:a', 'cloud:b']);
    final writes = f.store.writes.length;
    f.engine.emit(
      f.engine.state.copyWith(
        status: PlaybackStatus.playing,
        position: const Duration(seconds: 25),
      ),
    );
    await Future<void>.value();
    expect(f.store.writes.length, writes);
    expect(f.engine.preparations, 0);
    expect((await f.database.getRecentHistory()).single.lastPositionMs, 12345);
  });

  test('accepted producer continuation survives retirement and expires after its callback', () async {
    final f = await _fixture();
    final producer = f.gate();
    PlaybackContinuation? retained;
    final work = f.playback.withAcceptedContinuation((continuation) async {
      retained = continuation;
      await producer.hold();
      await continuation.playQueue(_tracks, startIndex: 1);
      await continuation.setCrossfadeSettings(
        const CrossfadeSettings(enabled: true),
      );
    });
    await producer.entered.future;
    f.retire();
    var drained = false;
    final drain = f.playback.drainForRetirement().then((_) => drained = true);
    await Future<void>.value();
    expect(drained, isFalse);
    await expectLater(
      f.playback.withAcceptedContinuation((_) async {}),
      throwsStateError,
    );
    producer.open();
    await work;
    await drain;
    expect(f.engine.loads, 1);
    expect(f.engine.plays, 1);
    expect(f.engine.pauses, 1);
    expect(f.playback.queueIndex, 1);
    expect(f.engine.fade.enabled, isTrue);
    expect(f.preferences.playbackSession!.currentIndex, 1);
    expect(() => retained!.playQueue(_tracks), throwsStateError);
    expect(
      () => retained!.setCrossfadeSettings(const CrossfadeSettings()),
      throwsStateError,
    );
  });

  test('retirement waits an admitted relocation and its already queued private setting', () async {
    final f = await _fixture();
    await f.playback.playQueue(_tracks);
    final commit = f.gate();
    final relocating = f.playback.withLocalSourceRelocation<int>(
      affectedTrackIds: {},
      commit: () async {
        await commit.hold();
        return (value: 7, tracks: _tracks);
      },
    );
    await commit.entered.future;
    final setting = f.playback.setPlaybackRate(1.75);
    f.retire();
    var drained = false;
    final drain = f.playback.drainForRetirement().then((_) => drained = true);
    await Future<void>.value();
    expect(drained, isFalse);
    commit.open();
    expect(await relocating, 7);
    await setting;
    await drain;
    expect(f.preferences.playbackRate, 1.75);
    expect(f.playback.playbackRate, 1.75);
    expect(f.preferences.playbackSession!.queueIds, ['cloud:a', 'cloud:b']);
    expect(f.engine.loads, 1);
    expect(f.engine.disposals + f.media.disposals, 0);
  });

  test('an unawaited relocation child keeps retirement pending after its admitted producer callback ends', () async {
    final f = await _fixture();
    final local = _tracks.first.copyWith(
      id: 'local:fixture',
      sourceId: 'local-fixture',
      sourceType: MusicSourceType.local,
      filePath: 'content://fixture/original.flac',
    );
    final relocated = local.copyWith(
      filePath: 'content://fixture/relocated.flac',
    );
    await f.database.upsertTracks([local]);
    await f.playback.playQueue([local]);
    final producer = f.gate();
    final commit = f.gate();
    final native = f.gate();
    f.engine.loadGate = native;
    Future<int>? relocation;
    final outer = f.playback.withAcceptedContinuation((continuation) async {
      await producer.hold();
      relocation = continuation.withLocalSourceRelocation<int>(
        affectedTrackIds: {local.id},
        commit: () async {
          await commit.hold();
          await f.database.upsertTracks([relocated]);
          return (value: 9, tracks: [relocated]);
        },
      );
      // The producer is done, but the accepted child owns its actual tail.
      relocation!.ignore();
    });
    await producer.entered.future;
    f.retire();
    var drained = false;
    final drain = f.playback.drainForRetirement().then((_) => drained = true);
    producer.open();
    await outer;
    await commit.entered.future;
    expect(drained, isFalse);
    expect((await f.database.getTrackById(local.id))!.filePath, local.filePath);
    commit.open();
    await native.entered.future;
    expect(drained, isFalse);
    expect(f.engine.disposals + f.media.disposals, 0);
    native.open();
    expect(await relocation, 9);
    await drain;
    expect(
      (await f.database.getTrackById(local.id))!.filePath,
      relocated.filePath,
    );
    expect(f.playback.currentTrack!.filePath, relocated.filePath);
    expect(f.playback.status, PlaybackStatus.paused);
    expect(f.engine.loads, 2);
    expect(f.preferences.playbackSession!.queueIds, [local.id]);
  });

  test('retirement drains a source resolution already accepted before the gate closes', () async {
    final f = await _fixture();
    final source = f.gate();
    f.gateway.gate = source;
    final selection = f.playback.playQueue(_tracks, startIndex: 1);
    await source.entered.future;
    f.retire();
    var drained = false;
    final drain = f.playback.drainForRetirement().then((_) => drained = true);
    await Future<void>.value();
    expect(drained, isFalse);
    expect(f.engine.loads, 0);
    source.open();
    await selection;
    await drain;
    expect(f.engine.loads, 1);
    expect(f.engine.plays, 1);
    expect(f.engine.pauses, 1);
    expect(f.preferences.playbackSession!.currentIndex, 1);
    expect(f.playback.status, PlaybackStatus.paused);
    expect(f.media.disposals + f.engine.disposals, 0);
  });

  test('begin retirement synchronously revokes timer and successor admission during reentrant cancellation', () async {
    final f = await _fixture();
    await f.playback.playQueue(_tracks);
    f.playback.setSleepTimer(after: const Duration(minutes: 1));
    Future<void>? rejectedPlay;
    f.engine.onCancellation = () {
      rejectedPlay = f.media.controls.play();
      rejectedPlay!.ignore();
      f.engine.emit(
        f.engine.state.copyWith(
          status: PlaybackStatus.completed,
          position: const Duration(seconds: 30),
        ),
      );
    };
    // Exercise the controller's own gate even before the shared lifecycle flips.
    f.playback.beginRetirement();
    await expectLater(rejectedPlay!, throwsStateError);
    expect(f.playback.sleepDeadline, isNull);
    expect(
      () => f.playback.setSleepTimer(afterCurrentTrack: true),
      throwsStateError,
    );
    await f.playback.drainForRetirement();
    expect(f.engine.loads, 1);
    expect(f.engine.plays, 1);
    expect(f.engine.preparations, 0);
  });

  test(
    'prepared retirement keeps all persistence disabled and never loads media',
    () async {
      final f = await _fixture(prepared: true);
      await f.preferences.setPlaybackSession(
        PlaybackSessionSnapshot(
          queueIds: ['cloud:a', 'cloud:b', 'cloud:a'],
          currentIndex: 2,
          position: const Duration(microseconds: 12000123),
        ),
      );
      final saved = f.preferences.playbackSession!.encode();
      f.store.writes.clear();
      await f.playback.hydratePreparedSession(
        snapshot: f.preferences.playbackSession,
        tracks: _tracks,
      );
      f.retire();
      await f.playback.drainForRetirement();
      await f.playback.close();
      expect(f.store.writes, isEmpty);
      expect(f.preferences.playbackSession!.encode(), saved);
      expect(f.engine.loads + f.engine.plays + f.engine.pauses, 0);
      expect(await f.database.getRecentHistory(), isEmpty);
      expect(f.media.publications, 0);
    },
  );

  test('failed final session ACK cannot certify writer retirement or release the native lease', () async {
    final f = await _fixture(allowCloseFailure: true);
    await f.playback.playQueue(_tracks);
    await f.playback.flushSession();
    f.store.rejectedKey = 'tuneberth.playback.session';
    f.retire();
    final drain = f.playback.drainForRetirement();
    await expectLater(drain, throwsA(anything));
    expect(identical(drain, f.playback.drainForRetirement()), isTrue);
    await expectLater(f.playback.close(), throwsA(anything));
    expect(f.media.disposals + f.engine.disposals, 0);
    expect(f.playback.hasDrainedNonMediaOperations, isFalse);
  });

  test('failed final history write prevents restore even after native pause and session save', () async {
    final f = await _fixture(allowCloseFailure: true);
    await f.playback.playQueue(_tracks);
    await f.playback.flushSession();
    final failure = StateError('Injected durable history failure');
    f.repository.historyFailure = failure;
    f.retire();
    await expectLater(f.playback.drainForRetirement(), throwsA(same(failure)));
    await expectLater(f.playback.close(), throwsA(same(failure)));
    expect(f.media.disposals + f.engine.disposals, 0);
  });

  test('successful final progress cannot confirm or replay an uncertain earlier play-count increment', () async {
    final f = await _fixture(allowCloseFailure: true);
    final failure = StateError('Unconfirmed additive play count');
    f.repository.historyFailure = failure;
    await f.playback.playQueue(_tracks);
    await f.playback.flushSession();
    expect(await f.database.getRecentHistory(), isEmpty);
    f.repository.historyFailure = null;
    f.engine.emit(
      f.engine.state.copyWith(position: const Duration(seconds: 8)),
    );
    f.retire();
    await expectLater(f.playback.drainForRetirement(), throwsA(same(failure)));
    final entries = await f.database.getRecentHistory();
    expect(entries.single.lastPositionMs, 8000);
    expect(
      entries.single.playCount,
      0,
      reason:
          'An uncertain additive mutation must never be automatically replayed',
    );
    await expectLater(f.playback.close(), throwsA(same(failure)));
    expect(f.media.disposals + f.engine.disposals, 0);
  });
}
