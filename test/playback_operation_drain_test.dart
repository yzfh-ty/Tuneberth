import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
// Inject a delayed platform acknowledgement, rather than a fake preference API.
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:tuneberth/core/network/cloud115_gateway.dart';
import 'package:tuneberth/core/storage/app_preferences.dart';
import 'package:tuneberth/features/library/data/tuneberth_library_repository.dart';
import 'package:tuneberth/features/library/domain/music_playlist.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/playback/data/media_kit_playback_engine.dart';
import 'package:tuneberth/features/playback/domain/crossfade_control.dart';
import 'package:tuneberth/features/playback/domain/playback_engine.dart';
import 'package:tuneberth/features/playback/domain/playback_source.dart';
import 'package:tuneberth/features/playback/domain/playback_transition.dart';
import 'package:tuneberth/features/playback/domain/system_media_health.dart';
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

  Future<void> wait() {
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
  final writes = <String>[];

  @override
  Future<bool> setValue(String valueType, String key, Object value) async {
    writes.add(key);
    if (key.endsWith(delayedKey ?? '\u0000')) await gate?.wait();
    return super.setValue(valueType, key, value);
  }
}

final class _Gateway extends Fake implements Cloud115Gateway {
  _Gate? gate;
  int resolutions = 0;

  @override
  int get sessionEpoch => 0;

  @override
  Future<PlaybackSource> resolvePlayback(
    String trackId, {
    String? pickCode,
    bool forceRefresh = false,
  }) async {
    resolutions++;
    await gate?.wait();
    return PlaybackSource(
      trackId: trackId,
      // Library IDs contain ':', which is forbidden inside a Windows filename.
      uri: Uri.file(
        '${Platform.isWindows ? 'C:' : ''}/authorized-fixture/${trackId.replaceAll(':', '_')}.flac',
      ),
    );
  }
}

final class _Engine extends NoopPlaybackEngine
    implements SuccessorPlaybackControl {
  final events = <String>[];
  final statesController = StreamController<PlaybackState>.broadcast(
    sync: true,
  );
  final transitionsController = StreamController<PlaybackTransition>.broadcast(
    sync: true,
  );
  _Gate? volumeGate;
  _Gate? muteGate;
  _Gate? prepareGate;
  _Gate? lateCancellationGate;
  void Function()? onVolume;
  void Function()? onCancellation;
  int tokenCancellations = 0;
  int preparations = 0;
  PlaybackState state = const PlaybackState(status: PlaybackStatus.idle);
  PlaybackOccurrence? occurrence;

  @override
  Stream<PlaybackState> get states => statesController.stream;

  @override
  Stream<PlaybackTransition> get transitions => transitionsController.stream;

  @override
  SuccessorCapability get successorCapability =>
      const SuccessorCapability(nativeAvailable: true);

  @override
  PlaybackOccurrence? get currentOccurrence => occurrence;

  void emit(PlaybackState value) {
    state = value.copyWith(occurrenceToken: occurrence?.token);
    statesController.add(state);
  }

  @override
  Future<void> load(
    PlaybackSource source, {
    Duration position = Duration.zero,
  }) async {
    events.add('load');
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
    events.add('play');
    emit(state.copyWith(status: PlaybackStatus.playing));
  }

  @override
  Future<void> setVolume(double volume) async {
    events.add('volume:$volume');
    onVolume?.call();
    await volumeGate?.wait();
  }

  @override
  Future<void> setMuted(bool muted) async {
    events.add('muted:$muted');
    await muteGate?.wait();
  }

  @override
  Future<PreparedSuccessor> prepareNext(SuccessorPlan plan) async {
    preparations++;
    await prepareGate?.wait();
    return PreparedSuccessor(
      planToken: plan.planToken,
      level: SuccessorPreparationLevel.nativeQueued,
    );
  }

  @override
  Future<void> cancelPreparedNext([Object? planToken]) async {
    onCancellation?.call();
    if (planToken != null) {
      tokenCancellations++;
      await lateCancellationGate?.wait();
    }
  }

  @override
  Future<void> dispose() async {
    events.add('dispose');
    await statesController.close();
    await transitionsController.close();
    await super.dispose();
  }
}

final class _MediaSession
    implements SystemMediaSession, SystemMediaDiagnostics {
  late SystemMediaControls controls;
  final events = <String>[];
  _Gate? queueGate;
  _Gate? reconnectGate;
  _Gate? republishGate;
  bool disposed = false;

  @override
  SystemMediaHealth get health => const SystemMediaHealth(
    status: SystemMediaStatus.degraded,
    message: 'Fixture',
    canReconnect: true,
    canRepublish: true,
  );

  @override
  Stream<SystemMediaHealth> get healthChanges => const Stream.empty();

  @override
  void bindControls(SystemMediaControls value) => controls = value;

  @override
  Future<void> updateMetadata(MusicTrack? track) async {
    expect(disposed, isFalse);
    events.add('metadata');
  }

  @override
  Future<void> updateQueueMetadata(
    List<MusicTrack> tracks,
    int currentIndex,
  ) async {
    expect(disposed, isFalse);
    events.add('queue');
    await queueGate?.wait();
    expect(disposed, isFalse);
  }

  @override
  Future<void> updatePlaybackState(
    PlaybackState state, {
    bool canGoNext = false,
    bool canGoPrevious = false,
  }) async {
    expect(disposed, isFalse);
    events.add('state');
  }

  @override
  Future<void> reconnect() async {
    events.add('reconnect');
    await reconnectGate?.wait();
    expect(disposed, isFalse);
  }

  @override
  Future<void> republishLatest() async {
    events.add('republish');
    await republishGate?.wait();
    expect(disposed, isFalse);
  }

  @override
  Future<void> dispose() async {
    disposed = true;
    events.add('dispose');
  }
}

final class _Repository extends Fake implements TuneberthLibraryRepository {
  _Gate? historyReadGate;
  _Gate? historyDeleteGate;
  int reads = 0;
  int deletes = 0;

  @override
  Future<List<PlayHistoryEntry>> getRecentHistory({int limit = 50}) async {
    reads++;
    await historyReadGate?.wait();
    return [];
  }

  @override
  Future<List<MusicTrack>> loadAllRawTracks() async => _tracks;

  @override
  Future<void> clearHistory() async {
    deletes++;
    await historyDeleteGate?.wait();
  }
}

final class _Fixture {
  _Fixture(this.preferences, this.store, this.repository) {
    coordinator = PlaybackCoordinator(
      engine: engine,
      cloudGateway: gateway,
      preferences: preferences,
      mediaSession: media,
      repository: repository,
    );
  }

  final AppPreferences preferences;
  final _Store store;
  final _Repository? repository;
  final engine = _Engine();
  final gateway = _Gateway();
  final media = _MediaSession();
  final gates = <_Gate>[];
  late final PlaybackCoordinator coordinator;

  _Gate gate() {
    final result = _Gate();
    gates.add(result);
    return result;
  }

  Future<void> close() async {
    for (final gate in gates) {
      gate.open();
    }
    engine.onVolume = null;
    engine.onCancellation = null;
    await coordinator.close();
    await engine.dispose();
  }
}

Future<void> _settle() => Future<void>.delayed(Duration.zero);

Future<_Fixture> _fixture({bool withRepository = false}) async {
  SharedPreferences.setMockInitialValues({});
  final store = _Store();
  SharedPreferencesStorePlatform.instance = store;
  final preferences = await AppPreferences.load();
  final fixture = _Fixture(
    preferences,
    store,
    withRepository ? _Repository() : null,
  );
  addTearDown(fixture.close);
  await _settle();
  fixture.store.writes.clear();
  fixture.engine.events.clear();
  fixture.media.events.clear();
  return fixture;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (final mute in [false, true]) {
    test('close drains accepted ${mute ? 'mute' : 'volume'} through native '
        'and durable preference acknowledgements', () async {
      final f = await _fixture();
      final native = f.gate();
      final storage = f.gate();
      if (mute) {
        f.engine.muteGate = native;
      } else {
        f.engine.volumeGate = native;
      }
      f.store
        ..delayedKey = mute
            ? 'tuneberth.playback.muted'
            : 'tuneberth.playback.volume'
        ..gate = storage;
      final setting = mute
          ? f.coordinator.toggleMute()
          : f.coordinator.setVolume(0.31);
      await native.entered.future;
      var closed = false;
      final closing = f.coordinator.close().then((_) => closed = true);
      await _settle();
      expect(closed, isFalse);
      expect(f.media.disposed, isFalse);
      native.open();
      await storage.entered.future;
      await _settle();
      expect(closed, isFalse);
      expect(f.media.disposed, isFalse);
      storage.open();
      await setting;
      await closing;
      expect(f.media.disposed, isTrue);
      if (mute) {
        expect(f.preferences.muted, isTrue);
      } else {
        expect(f.preferences.volume, 0.31);
      }
    });
  }

  test(
    'close owns an accepted retry save without replaying native audio',
    () async {
      final f = await _fixture();
      await f.coordinator.setVolume(0.41);
      f.engine.events.clear();
      final gate = f.gate();
      f.store
        ..delayedKey = 'tuneberth.playback.volume'
        ..gate = gate;
      final saving = f.coordinator.retryAudioSettingsSave();
      await gate.entered.future;
      var closed = false;
      final closing = f.coordinator.close().then((_) => closed = true);
      await _settle();
      expect(closed, isFalse);
      expect(f.media.disposed, isFalse);
      gate.open();
      await saving;
      await closing;
      expect(f.engine.events, isEmpty);
      expect(f.preferences.volume, 0.41);
    },
  );

  test(
    'synchronous native reentry cannot outrun accepted operation admission',
    () async {
      final f = await _fixture();
      final gate = f.gate();
      f.engine.volumeGate = gate;
      Future<void>? reentrantClose;
      f.engine.onVolume = () => reentrantClose = f.coordinator.close();
      final setting = f.coordinator.setVolume(0.21);
      await gate.entered.future;
      expect(reentrantClose, isNotNull);
      expect(identical(reentrantClose, f.coordinator.close()), isTrue);
      await _settle();
      expect(f.media.disposed, isFalse);
      gate.open();
      await setting;
      await reentrantClose;
      expect(f.preferences.volume, 0.21);
      expect(f.media.disposed, isTrue);
    },
  );

  test(
    'close installs its shared result before synchronous native cancellation',
    () async {
      final f = await _fixture();
      await f.coordinator.playQueue(_tracks);
      expect(f.coordinator.status, PlaybackStatus.playing);
      expect(f.engine.events, containsAllInOrder(['load', 'play']));
      Future<void>? reentrantClose;
      f.engine.onCancellation = () {
        reentrantClose = f.coordinator.close();
        // Native cancellation may reconcile its last timeline synchronously,
        // before the coordinator has advanced its disposed generation.
        f.engine.emit(
          f.engine.state.copyWith(
            status: PlaybackStatus.playing,
            position: const Duration(seconds: 24),
          ),
        );
      };
      final closing = f.coordinator.close();
      expect(identical(reentrantClose, closing), isTrue);
      await closing;
      expect(f.engine.preparations, 0);
      expect(f.media.disposed, isTrue);
    },
  );

  test(
    'listener close stops admission while the accepted save still drains',
    () async {
      final f = await _fixture();
      final gate = f.gate();
      f.store
        ..delayedKey = 'tuneberth.playback.volume'
        ..gate = gate;
      Future<void>? listenerClose;
      f.coordinator.addListener(() => listenerClose = f.coordinator.close());
      final setting = f.coordinator.setVolume(0.32);
      await gate.entered.future;
      expect(listenerClose, isNotNull);
      expect(identical(listenerClose, f.coordinator.close()), isTrue);
      await expectLater(f.coordinator.toggleMute(), throwsStateError);
      await _settle();
      expect(f.media.disposed, isFalse);
      gate.open();
      await setting;
      await listenerClose;
      expect(f.preferences.volume, 0.32);
      expect(f.media.disposed, isTrue);
    },
  );

  test(
    'close waits for selection source resolution and cancels its native load',
    () async {
      final f = await _fixture();
      final gate = f.gate();
      f.gateway.gate = gate;
      final playing = f.coordinator.playQueue(_tracks);
      await gate.entered.future;
      var closed = false;
      final closing = f.coordinator.close().then((_) => closed = true);
      await _settle();
      expect(closed, isFalse);
      expect(f.media.disposed, isFalse);
      gate.open();
      await playing;
      await closing;
      expect(f.engine.events, isNot(contains('load')));
      expect(f.engine.events, isNot(contains('play')));
    },
  );

  test(
    'unawaited queue publication drains before its media session is disposed',
    () async {
      final f = await _fixture();
      final gate = f.gate();
      f.media.queueGate = gate;
      f.coordinator.addTracksToQueue(_tracks);
      await gate.entered.future;
      var closed = false;
      final closing = f.coordinator.close().then((_) => closed = true);
      await _settle();
      expect(closed, isFalse);
      expect(f.media.disposed, isFalse);
      gate.open();
      await closing;
      expect(f.media.events.last, 'dispose');
      expect(f.media.events.where((event) => event == 'metadata'), isEmpty);
    },
  );

  for (final reconnect in [true, false]) {
    test(
      'close drains accepted media ${reconnect ? 'reconnect' : 'republish'}',
      () async {
        final f = await _fixture();
        final gate = f.gate();
        if (reconnect) {
          f.media.reconnectGate = gate;
        } else {
          f.media.republishGate = gate;
        }
        final operation = reconnect
            ? f.coordinator.reconnectSystemMedia()
            : f.coordinator.republishSystemMedia();
        await gate.entered.future;
        var closed = false;
        final closing = f.coordinator.close().then((_) => closed = true);
        await _settle();
        expect(closed, isFalse);
        expect(f.media.disposed, isFalse);
        gate.open();
        await operation;
        await closing;
        expect(f.media.events.last, 'dispose');
      },
    );
  }

  test(
    'late prepared successor and its subsequent cancellation both drain',
    () async {
      final f = await _fixture();
      await f.coordinator.playQueue(_tracks);
      expect(f.coordinator.status, PlaybackStatus.playing);
      expect(f.engine.events, containsAllInOrder(['load', 'play']));
      final preparation = f.gate();
      final cancellation = f.gate();
      f.engine
        ..prepareGate = preparation
        ..lateCancellationGate = cancellation;
      f.engine.emit(
        f.engine.state.copyWith(
          status: PlaybackStatus.playing,
          position: const Duration(seconds: 24),
        ),
      );
      await preparation.entered.future.timeout(
        const Duration(seconds: 5),
        onTimeout: () => fail('Native prepareNext was never reached'),
      );
      var closed = false;
      final closing = f.coordinator.close().then((_) => closed = true);
      await _settle();
      expect(closed, isFalse);
      expect(f.media.disposed, isFalse);
      preparation.open();
      await cancellation.entered.future.timeout(
        const Duration(seconds: 5),
        onTimeout: () => fail('The late prepared token was not cancelled'),
      );
      await _settle();
      expect(closed, isFalse);
      expect(f.media.disposed, isFalse);
      cancellation.open();
      await closing;
      expect(f.engine.preparations, 1);
      expect(f.engine.tokenCancellations, 1);
      expect(f.media.disposed, isTrue);
    },
  );

  test(
    'close drains an accepted history read through its final track lookup',
    () async {
      final f = await _fixture(withRepository: true);
      final gate = f.gate();
      f.repository!.historyReadGate = gate;
      final reading = f.coordinator.recentHistory();
      await gate.entered.future;
      var closed = false;
      final closing = f.coordinator.close().then((_) => closed = true);
      await _settle();
      expect(closed, isFalse);
      gate.open();
      expect(await reading, isEmpty);
      await closing;
      expect(f.repository!.reads, 1);
    },
  );

  test(
    'close drains an accepted history deletion and rejects a late one',
    () async {
      final f = await _fixture(withRepository: true);
      final gate = f.gate();
      f.repository!.historyDeleteGate = gate;
      final deleting = f.coordinator.clearHistory();
      await gate.entered.future;
      var closed = false;
      final closing = f.coordinator.close().then((_) => closed = true);
      await expectLater(f.coordinator.clearHistory(), throwsStateError);
      expect(closed, isFalse);
      gate.open();
      await deleting;
      await closing;
      expect(f.repository!.deletes, 1);
    },
  );

  test(
    'closed admission rejects setters and reads without native or storage I/O',
    () async {
      final f = await _fixture(withRepository: true);
      await f.coordinator.close();
      final engineEvents = List<String>.of(f.engine.events);
      final mediaEvents = List<String>.of(f.media.events);
      final writes = List<String>.of(f.store.writes);
      for (final operation in <Future<Object?> Function()>[
        () => f.coordinator.setVolume(0.5),
        f.coordinator.toggleMute,
        f.coordinator.retryAudioSettingsSave,
        () => f.coordinator.setPlaybackRate(1.25),
        () => f.coordinator.setAudioDevice('auto'),
        f.coordinator.retryAudioDevice,
        () => f.coordinator.setCrossfadeSettings(const CrossfadeSettings()),
        f.coordinator.recentHistory,
        () => f.coordinator.removeHistory('cloud:a'),
        f.coordinator.clearHistory,
      ]) {
        await expectLater(operation(), throwsStateError);
      }
      // Existing selection/media-key/diagnostic APIs keep their quiet closed
      // no-op contract without touching the released session.
      await f.media.controls.play();
      await f.media.controls.next();
      await f.media.controls.seek(const Duration(seconds: 5));
      await f.coordinator.reconnectSystemMedia();
      await f.coordinator.republishSystemMedia();
      await f.coordinator.refreshAudioDevices();
      f.coordinator.addTracksToQueue(_tracks);
      f.coordinator.invalidateCloudSuccessor();
      await _settle();
      expect(f.engine.events, engineEvents);
      expect(f.media.events, mediaEvents);
      expect(f.store.writes, writes);
      expect(f.gateway.resolutions, 0);
      expect(f.repository!.reads, 0);
      expect(f.repository!.deletes, 0);
    },
  );
}
