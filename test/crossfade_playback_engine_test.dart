import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/features/playback/data/crossfade_playback_engine.dart';
import 'package:tuneberth/features/playback/domain/crossfade_control.dart';
import 'package:tuneberth/features/playback/domain/playback_engine.dart';
import 'package:tuneberth/features/playback/domain/playback_source.dart';
import 'package:tuneberth/features/playback/domain/playback_transition.dart';

PlaybackSource _file(String id) => PlaybackSource(
  trackId: id,
  uri: Uri.file(Platform.isWindows ? 'C:/music/$id.wav' : '/music/$id.wav'),
);

final class _Deck implements CrossfadeDeck {
  final updates = StreamController<PlaybackState>.broadcast(sync: true);
  final commits = StreamController<PlaybackTransition>.broadcast(sync: true);
  final retirements = StreamController<PlaybackOccurrence>.broadcast(
    sync: true,
  );
  final gains = <double>[];
  final loaded = <PlaybackOccurrence>[];
  PlaybackState state = const PlaybackState(status: PlaybackStatus.idle);
  PlaybackOccurrence? occurrence;
  double gain = 1;
  double volume = 0.7;
  double rate = 1;
  bool muted = false;
  bool paused = true;
  bool disposed = false;
  bool failDispose = false;
  bool failPrepare = false;
  bool failLoad = false;
  String? failLoadTrackId;
  bool failPlay = false;
  bool failPause = false;
  bool failGain = false;
  bool failRate = false;
  bool rejectRateRollback = false;
  bool gainConfirmed = true;
  bool rejectDevice = false;
  bool failDeviceReadsAfterSet = false;
  bool deviceWasSet = false;
  String deviceId = 'auto';
  int pauseCalls = 0;
  int disposeCalls = 0;
  int playCalls = 0;
  int prepareCalls = 0;
  int cancelCalls = 0;
  Completer<void>? loadBarrier;
  Completer<void>? playBarrier;
  Completer<void>? gainBarrier;
  Completer<void>? cancelBarrier;
  PlaybackSource? nativeSource;
  bool emitPlaying = true;
  bool supportsHttp = true;
  bool supportsDescriptors = false;
  @override
  Stream<PlaybackState> get states => updates.stream;
  @override
  Stream<PlaybackTransition> get transitions => commits.stream;
  @override
  Stream<PlaybackOccurrence> get retiredOccurrences => retirements.stream;
  @override
  PlaybackOccurrence? get currentOccurrence => occurrence;
  @override
  PlaybackState get lastPlaybackState => state;
  @override
  bool get transitionGainConfirmed => gainConfirmed;
  @override
  bool get supportsPlaybackRate => true;
  @override
  double get playbackRate => rate;
  @override
  SuccessorCapability get successorCapability => SuccessorCapability(
    nativeAvailable: true,
    supportsHttpSources: supportsHttp,
    supportsFileDescriptors: supportsDescriptors,
  );

  void emit(PlaybackStatus status, {Duration? position, Duration? duration}) {
    if (disposed) return;
    state = PlaybackState(
      status: status,
      trackId: occurrence?.trackId,
      occurrenceToken: occurrence?.token,
      position: position ?? state.position,
      duration: duration ?? state.duration,
      playbackRate: rate,
    );
    updates.add(state);
  }

  @override
  Future<void> initializeNativeCapabilities() async {}
  @override
  Future<void> load(
    PlaybackSource source, {
    Duration position = Duration.zero,
  }) => loadOccurrence(
    source,
    PlaybackOccurrence(trackId: source.trackId),
    position: position,
  );
  @override
  Future<void> loadOccurrence(
    PlaybackSource source,
    PlaybackOccurrence value, {
    Duration position = Duration.zero,
  }) async {
    occurrence = value;
    loaded.add(value);
    await loadBarrier?.future;
    if (failLoad || source.trackId == failLoadTrackId) {
      throw StateError('load rejected');
    }
    nativeSource = source;
    paused = true;
    emit(
      PlaybackStatus.paused,
      position: position,
      duration: const Duration(seconds: 10),
    );
  }

  @override
  Future<void> play() async {
    playCalls++;
    final pauses = pauseCalls;
    await playBarrier?.future;
    if (failPlay) throw StateError('play rejected');
    if (disposed || pauses != pauseCalls) return;
    paused = false;
    if (emitPlaying) emit(PlaybackStatus.playing);
  }

  @override
  Future<void> pause() async {
    pauseCalls++;
    if (failPause) throw StateError('pause rejected');
    paused = true;
    if (occurrence != null && state.status != PlaybackStatus.completed) {
      emit(PlaybackStatus.paused);
    }
  }

  @override
  Future<void> seek(Duration position) async =>
      emit(state.status, position: position);
  @override
  Future<void> stop() async {
    paused = true;
    emit(PlaybackStatus.idle);
  }

  @override
  Future<void> setVolume(double value) async {
    volume = value;
  }

  @override
  Future<void> setMuted(bool value) async {
    muted = value;
  }

  @override
  Future<void> setTransitionGain(double value) async {
    await gainBarrier?.future;
    if (failGain) {
      gainConfirmed = false;
      throw StateError('gain rejected');
    }
    if (disposed) return;
    gain = value;
    gains.add(value);
    gainConfirmed = true;
  }

  @override
  Future<void> setPlaybackRate(double value) async {
    if ((failRate && value != 1) || (rejectRateRollback && value == 1)) {
      throw StateError('rate rejected');
    }
    rate = value;
  }

  @override
  Future<List<AudioOutputDeviceInfo>> listAudioDevices() async => const [
    AudioOutputDeviceInfo(id: 'auto', label: 'Default'),
    AudioOutputDeviceInfo(id: 'test', label: 'Test device'),
  ];
  @override
  Future<void> setAudioDevice(String value) async {
    deviceWasSet = true;
    if (!rejectDevice) deviceId = value;
  }

  @override
  Future<String> readAudioDeviceId() async {
    if (failDeviceReadsAfterSet && deviceWasSet) {
      throw StateError('device readback failed');
    }
    return deviceId;
  }

  @override
  Future<PreparedSuccessor> prepareNext(SuccessorPlan plan) async {
    prepareCalls++;
    if (failPrepare) throw StateError('prepare rejected');
    return PreparedSuccessor(
      planToken: plan.planToken,
      level: SuccessorPreparationLevel.nativeQueued,
    );
  }

  @override
  Future<void> cancelPreparedNext([Object? token]) async {
    cancelCalls++;
    await cancelBarrier?.future;
  }

  @override
  Future<void> dispose() async {
    disposeCalls++;
    if (failDispose) throw StateError('dispose rejected');
    if (disposed) return;
    disposed = true;
    paused = true;
    await updates.close();
    await commits.close();
    await retirements.close();
  }
}

final class _Fixture {
  _Fixture({
    bool enabled = true,
    bool outputAvailable = true,
    bool supportsHttpSources = false,
    bool supportsFileDescriptors = false,
    Future<void> Function(CrossfadeDeck)? configure,
    Future<void> Function(Future<void> Function())? settingsGate,
    Duration startTimeout = const Duration(milliseconds: 60),
  }) {
    engine = CrossfadePlaybackEngine(
      primary: primary,
      createStandby: () {
        final deck = _Deck();
        decks.add(deck);
        onCreate?.call(deck);
        return deck;
      },
      configureDeck:
          configure ??
          (deck) async {
            final fake = deck as _Deck;
            expect(fake.gain, 0);
            expect(fake.paused, isTrue);
          },
      runWhenSettingsConfirmed: settingsGate ?? (action) => action(),
      settings: CrossfadeSettings(enabled: enabled),
      outputCapability: CrossfadeCapability(
        available: outputAvailable,
        supportsHttpSources: supportsHttpSources,
        supportsFileDescriptors: supportsFileDescriptors,
      ),
      elapsed: () => now,
      automaticTick: false,
      startTimeout: startTimeout,
    );
  }
  final primary = _Deck();
  final decks = <_Deck>[];
  void Function(_Deck)? onCreate;
  Duration now = Duration.zero;
  late final CrossfadePlaybackEngine engine;
  _Deck get incoming => decks.last;
  Future<void> start() async {
    await engine.load(_file('a'));
    await engine.play();
  }

  SuccessorPlan plan({String id = 'b', PlaybackSource? source}) =>
      SuccessorPlan(
        planToken: Object(),
        fromOccurrence: engine.currentOccurrence!,
        toOccurrence: PlaybackOccurrence(trackId: id),
        source: source ?? _file(id),
        strategy: SuccessorTransitionStrategy.crossfade,
        crossfadeDuration: const Duration(seconds: 4),
      );
  Future<SuccessorPlan> arm({String id = 'b'}) async {
    final value = plan(id: id);
    await engine.prepareNext(value);
    return value;
  }

  Future<SuccessorPlan> overlap({String id = 'b'}) async {
    await start();
    final value = await arm(id: id);
    primary.emit(PlaybackStatus.playing, position: const Duration(seconds: 6));
    await engine.pump();
    return value;
  }

  Future<void> close() async {
    for (final deck in [primary, ...decks]) {
      deck.failDispose = false;
      deck.failGain = false;
      deck.failPause = false;
      deck.gainBarrier?.completeIfPending();
      deck.loadBarrier?.completeIfPending();
      deck.playBarrier?.completeIfPending();
      deck.cancelBarrier?.completeIfPending();
    }
    await engine.dispose();
  }
}

extension on Completer<void> {
  void completeIfPending() {
    if (!isCompleted) complete();
  }
}

Future<void> _flush() => Future<void>.delayed(Duration.zero);

void main() {
  PlaybackSource httpSource(String id) => PlaybackSource(
    trackId: id,
    uri: Uri.https('music.test', '/same-source'),
    headers: {'Authorization': 'credential-$id'},
    expiresAt: DateTime.utc(2030),
  );

  test(
    'HTTP overlap needs both host permission and a current deck bridge',
    () async {
      final defaultHost = _Fixture();
      addTearDown(defaultHost.close);
      await defaultHost.start();
      expect(
        defaultHost.engine.crossfadeCapability.supportsHttpSources,
        isFalse,
      );
      await expectLater(
        defaultHost.engine.prepareNext(
          defaultHost.plan(source: httpSource('b')),
        ),
        throwsStateError,
      );
      expect(defaultHost.decks, isEmpty);

      final missingBridge = _Fixture(supportsHttpSources: true);
      addTearDown(missingBridge.close);
      missingBridge.primary.supportsHttp = false;
      await missingBridge.start();
      expect(
        missingBridge.engine.successorCapability.supportsHttpSources,
        isFalse,
      );
      await expectLater(
        missingBridge.engine.prepareNext(
          missingBridge.plan(source: httpSource('b')),
        ),
        throwsStateError,
      );
      expect(missingBridge.decks, isEmpty);
    },
  );

  test(
    'paused standby is independently checked before receiving an HTTP source',
    () async {
      final f = _Fixture(supportsHttpSources: true);
      addTearDown(f.close);
      f.onCreate = (deck) => deck.supportsHttp = false;
      await f.start();
      final outgoing = f.engine.currentOccurrence;
      await expectLater(
        f.engine.prepareNext(f.plan(source: httpSource('b'))),
        throwsStateError,
      );
      expect(f.incoming.loaded, isEmpty);
      expect(f.incoming.disposed, isTrue);
      expect(f.engine.currentOccurrence, same(outgoing));
      expect(f.primary.paused, isFalse);
      expect(f.primary.gain, 1);
    },
  );

  test('HTTP current to file overlap keeps gain, identity, pause and seek boundaries', () async {
    final f = _Fixture(supportsHttpSources: true);
    addTearDown(f.close);
    await f.engine.load(httpSource('a'));
    await f.engine.play();
    expect(f.engine.crossfadeCapability.available, isTrue);
    expect(f.engine.successorCapability.supportsHttpSources, isTrue);
    final transitions = <PlaybackTransition>[];
    final tails = <OutgoingPlaybackEnded>[];
    f.engine.transitions.listen(transitions.add);
    f.engine.outgoingPlaybackEnded.listen(tails.add);
    final plan = await f.arm();
    f.primary.emit(
      PlaybackStatus.playing,
      position: const Duration(seconds: 6),
    );
    await f.engine.pump();
    expect(transitions.single.toOccurrence, same(plan.toOccurrence));
    expect(f.engine.currentOccurrence, same(plan.toOccurrence));
    expect(f.primary.nativeSource!.headers['Authorization'], 'credential-a');
    expect(f.incoming.nativeSource!.uri.isScheme('file'), isTrue);
    expect(f.incoming.gain, greaterThan(0));
    final gain = f.incoming.gain;
    await f.engine.pause();
    f.now += const Duration(seconds: 3);
    await f.engine.pump();
    expect(f.primary.paused, isTrue);
    expect(f.incoming.paused, isTrue);
    expect(f.incoming.gain, gain);
    await f.engine.play();
    await f.engine.seek(const Duration(seconds: 2));
    expect(f.primary.disposed, isTrue);
    expect(f.engine.currentOccurrence, same(plan.toOccurrence));
    expect(f.incoming.state.position, const Duration(seconds: 2));
    expect(f.incoming.gain, 1);
    expect(tails.single.occurrence, same(plan.fromOccurrence));
  });

  test('a failed HTTP tail retires privately without replacing the local incoming item', () async {
    final f = _Fixture(supportsHttpSources: true);
    addTearDown(f.close);
    await f.engine.load(httpSource('a'));
    await f.engine.play();
    final plan = await f.arm();
    f.primary.emit(
      PlaybackStatus.playing,
      position: const Duration(seconds: 6),
    );
    await f.engine.pump();
    final tails = <OutgoingPlaybackEnded>[];
    f.engine.outgoingPlaybackEnded.listen(tails.add);
    f.primary.emit(PlaybackStatus.error);
    await _flush();
    await f.engine.pump();
    expect(f.primary.disposed, isTrue);
    expect(f.engine.currentOccurrence, same(plan.toOccurrence));
    expect(f.incoming.state.status, PlaybackStatus.playing);
    expect(tails.single.completed, isFalse);
  });

  test(
    'descriptor overlap is opt-in and refuses credential-bearing descriptors',
    () async {
      final f = _Fixture(supportsFileDescriptors: true);
      addTearDown(f.close);
      f.primary.supportsDescriptors = true;
      f.onCreate = (deck) => deck.supportsDescriptors = true;
      final source = PlaybackSource(trackId: 'a', uri: Uri.parse('fd://10'));
      await f.engine.load(source);
      await f.engine.play();
      expect(f.engine.crossfadeCapability.available, isTrue);
      expect(f.engine.successorCapability.supportsFileDescriptors, isTrue);
      final retired = <PlaybackOccurrence>[];
      f.engine.retiredOccurrences.listen(retired.add);
      final invalid = f.plan(
        source: PlaybackSource(
          trackId: 'b',
          uri: Uri.parse('fd://11'),
          headers: {'Authorization': 'private'},
        ),
      );
      await expectLater(f.engine.prepareNext(invalid), throwsStateError);
      expect(retired.single, same(invalid.toOccurrence));
      expect(f.decks, isEmpty);
      expect(f.primary.disposed, isFalse);
      expect(f.engine.currentOccurrence, same(invalid.fromOccurrence));
    },
  );

  test(
    'invalid descriptor preflight never retires a reused active occurrence',
    () async {
      final f = _Fixture(supportsFileDescriptors: true);
      addTearDown(f.close);
      f.primary.supportsDescriptors = true;
      await f.engine.load(
        PlaybackSource(trackId: 'a', uri: Uri.parse('fd://10')),
      );
      await f.engine.play();
      final retired = <PlaybackOccurrence>[];
      f.engine.retiredOccurrences.listen(retired.add);
      final occurrence = f.engine.currentOccurrence!;
      final invalid = SuccessorPlan(
        planToken: Object(),
        fromOccurrence: occurrence,
        toOccurrence: occurrence,
        source: PlaybackSource(trackId: 'a', uri: Uri.parse('fd://11')),
        strategy: SuccessorTransitionStrategy.crossfade,
      );
      await expectLater(f.engine.prepareNext(invalid), throwsStateError);
      expect(retired, isEmpty);
      expect(f.primary.disposed, isFalse);
    },
  );

  test('delegated native transition updates source capability before enabling overlap', () async {
    final f = _Fixture(enabled: false);
    addTearDown(f.close);
    await f.start();
    final plan = SuccessorPlan(
      planToken: Object(),
      fromOccurrence: f.engine.currentOccurrence!,
      toOccurrence: PlaybackOccurrence(trackId: 'b'),
      source: PlaybackSource(
        trackId: 'b',
        uri: Uri.parse('https://example.invalid/b'),
      ),
    );
    await f.engine.prepareNext(plan);
    f.primary.occurrence = plan.toOccurrence;
    f.primary.commits.add(
      PlaybackTransition(
        planToken: plan.planToken,
        fromOccurrence: plan.fromOccurrence,
        toOccurrence: plan.toOccurrence,
        incomingPosition: Duration.zero,
        outgoingFinalPosition: const Duration(seconds: 10),
      ),
    );
    await f.engine.setCrossfadeSettings(const CrossfadeSettings(enabled: true));
    expect(f.engine.crossfadeCapability.available, isFalse);
    expect(f.engine.currentOccurrence?.token, same(plan.toOccurrence.token));
    expect(f.decks, isEmpty);
  });

  test(
    'rejected delegated native preparation does not fabricate a reader lease',
    () async {
      final f = _Fixture(enabled: false);
      addTearDown(f.close);
      await f.start();
      final retired = <PlaybackOccurrence>[];
      f.engine.retiredOccurrences.listen(retired.add);
      final plan = SuccessorPlan(
        planToken: Object(),
        fromOccurrence: f.engine.currentOccurrence!,
        toOccurrence: PlaybackOccurrence(trackId: 'b'),
        source: _file('b'),
      );
      f.primary.failPrepare = true;
      await expectLater(f.engine.prepareNext(plan), throwsStateError);
      await f.engine.dispose();
      expect(
        retired.any((item) => identical(item.token, plan.toOccurrence.token)),
        isFalse,
      );
    },
  );

  test(
    'device mutation with unverified rollback pauses and blocks every resume',
    () async {
      final f = _Fixture();
      addTearDown(f.close);
      await f.start();
      f.primary.failDeviceReadsAfterSet = true;
      await expectLater(f.engine.setAudioDevice('test'), throwsStateError);
      expect(f.primary.paused, isTrue);
      expect(f.engine.successorCapability.nativeAvailable, isFalse);
      final plays = f.primary.playCalls;
      await expectLater(f.engine.play(), throwsStateError);
      expect(f.primary.playCalls, plays);
      f.primary.failDeviceReadsAfterSet = false;
      await f.engine.setAudioDevice('auto');
      await f.engine.play();
      expect(f.primary.paused, isFalse);
    },
  );

  test('tail gain pause and disposal failure quarantines output until owning disposal succeeds', () async {
    final f = _Fixture();
    addTearDown(f.close);
    final ended = <OutgoingPlaybackEnded>[];
    f.engine.outgoingPlaybackEnded.listen(ended.add);
    await f.overlap();
    f.primary.failGain = true;
    f.primary.failPause = true;
    f.primary.failDispose = true;
    await expectLater(f.engine.finishOutgoingPlayback(), throwsStateError);
    expect(ended, isEmpty);
    expect(f.incoming.paused, isTrue);
    final plays = f.incoming.playCalls;
    final gains = f.incoming.gains.length;
    await expectLater(f.engine.play(), throwsStateError);
    expect(f.incoming.playCalls, plays);
    expect(f.incoming.gains.length, gains);
    expect(f.engine.successorCapability.nativeAvailable, isFalse);
    f.primary.failGain = false;
    f.primary.failPause = false;
    f.primary.failDispose = false;
    f.primary.emit(
      PlaybackStatus.playing,
      position: const Duration(seconds: 9),
    );
    await f.engine.finishOutgoingPlayback();
    await f.engine.play();
    expect(f.primary.disposed, isTrue);
    expect(f.incoming.gain, 1);
    expect(ended, hasLength(1));
    expect(ended.single.finalPosition, const Duration(seconds: 9));
  });

  test('delayed envelope cuts outgoing before boosting incoming to avoid a double-full window', () async {
    final f = _Fixture();
    addTearDown(f.close);
    await f.overlap();
    final initial = f.incoming.gain;
    f.primary.gainBarrier = Completer<void>();
    f.incoming.gainBarrier = Completer<void>();
    f.now = const Duration(seconds: 4);
    final pumping = f.engine.pump();
    await _flush();
    expect(f.incoming.gain, initial);
    f.primary.gainBarrier!.complete();
    await _flush();
    expect(f.primary.gain, 0);
    expect(f.incoming.gain, initial);
    f.incoming.gainBarrier!.complete();
    await pumping;
    expect(f.incoming.gain, 1);
    expect(f.primary.disposed, isTrue);
  });

  test(
    'settings default off and output verification is never inferred',
    () async {
      final f = _Fixture(enabled: false);
      addTearDown(f.close);
      await f.start();
      expect(f.engine.crossfadeSettings.enabled, isFalse);
      expect(f.engine.crossfadeCapability.outputVerified, isFalse);
      expect(f.decks, isEmpty);
      await expectLater(f.engine.prepareNext(f.plan()), throwsStateError);
      final native = SuccessorPlan(
        planToken: Object(),
        fromOccurrence: f.engine.currentOccurrence!,
        toOccurrence: PlaybackOccurrence(trackId: 'b'),
        source: _file('b'),
      );
      await f.engine.prepareNext(native);
      expect(f.primary.prepareCalls, 1);
    },
  );

  test(
    'unsupported output and nonlocal sources cannot enter overlap',
    () async {
      final f = _Fixture(outputAvailable: false);
      addTearDown(f.close);
      await f.start();
      await expectLater(f.engine.prepareNext(f.plan()), throwsStateError);
      expect(f.decks, isEmpty);
      final g = _Fixture();
      addTearDown(g.close);
      await g.start();
      for (final source in [
        PlaybackSource(
          trackId: 'b',
          uri: Uri.parse('https://example.invalid/b'),
        ),
        PlaybackSource(trackId: 'b', uri: Uri.parse('fd://43')),
        PlaybackSource(
          trackId: 'b',
          uri: Uri.file('C:/b.wav'),
          headers: {'X-Test': 'secret'},
        ),
      ]) {
        await expectLater(
          g.engine.prepareNext(g.plan(source: source)),
          throwsStateError,
        );
      }
      expect(g.decks, isEmpty);
    },
  );

  test(
    'public load registers identity synchronously before native await',
    () async {
      final f = _Fixture();
      addTearDown(f.close);
      f.primary.loadBarrier = Completer<void>();
      final loading = f.engine.load(_file('a'));
      final identity = f.engine.currentOccurrence;
      expect(identity?.trackId, 'a');
      await _flush();
      expect(f.primary.loaded.single.token, same(identity!.token));
      f.primary.loadBarrier!.complete();
      await loading;
    },
  );

  test('failed replacement pause cannot resume the old source under a new identity', () async {
    final f = _Fixture();
    addTearDown(f.close);
    final states = <PlaybackState>[];
    f.engine.states.listen(states.add);
    await f.start();
    final oldIdentity = f.engine.currentOccurrence!;
    f.primary.failPause = true;
    await expectLater(f.engine.load(_file('b')), throwsStateError);
    final failedIdentity = f.engine.currentOccurrence!;
    expect(failedIdentity.token, isNot(same(oldIdentity.token)));
    expect(f.primary.nativeSource?.trackId, 'a');
    f.primary.failPause = false;
    final plays = f.primary.playCalls;
    await expectLater(f.engine.play(), throwsStateError);
    expect(f.primary.playCalls, plays);
    expect(f.engine.successorCapability.nativeAvailable, isFalse);
    expect(f.engine.crossfadeCapability.available, isFalse);
    await _flush();
    final failures = states.where(
      (state) =>
          identical(state.occurrenceToken, failedIdentity.token) &&
          state.status == PlaybackStatus.error,
    );
    expect(failures, hasLength(1));
  });

  test('pause and stop surface the original owner failure without a catchError type error', () async {
    final f = _Fixture();
    addTearDown(f.close);
    await f.start();
    f.primary.failPause = true;
    final rejectedPause = throwsA(
      isA<StateError>().having(
        (error) => error.message,
        'message',
        'pause rejected',
      ),
    );
    await expectLater(f.engine.pause(), rejectedPause);
    await expectLater(f.engine.stop(), rejectedPause);
    // Disposal deliberately tolerates the failed pause and still destroys
    // its owner, without leaking an unhandled error from the early handler.
    await f.engine.dispose();
    expect(f.primary.disposed, isTrue);
  });

  test(
    'failed native replacement blocks play and seek until a successful reload',
    () async {
      final f = _Fixture();
      addTearDown(f.close);
      await f.start();
      f.primary.failLoad = true;
      await expectLater(f.engine.load(_file('b')), throwsStateError);
      expect(f.primary.nativeSource?.trackId, 'a');
      f.primary.failLoad = false;
      final plays = f.primary.playCalls;
      final gains = f.primary.gains.length;
      await expectLater(f.engine.play(), throwsStateError);
      await expectLater(
        f.engine.seek(const Duration(seconds: 3)),
        throwsStateError,
      );
      expect(f.primary.playCalls, plays);
      expect(f.primary.gains.skip(gains).every((gain) => gain == 0), isTrue);
      await f.engine.load(_file('c'));
      await f.engine.play();
      expect(f.primary.nativeSource?.trackId, 'c');
      expect(f.primary.paused, isFalse);
      expect(f.engine.currentOccurrence?.trackId, 'c');
    },
  );

  test(
    'failed initial configuration cannot play an unconfirmed source',
    () async {
      var failConfiguration = true;
      final f = _Fixture(
        configure: (_) async {
          if (failConfiguration) throw StateError('settings rejected');
        },
      );
      addTearDown(f.close);
      await expectLater(f.engine.load(_file('a')), throwsStateError);
      await expectLater(f.engine.play(), throwsStateError);
      expect(f.primary.playCalls, 0);
      failConfiguration = false;
      await f.engine.load(_file('b'));
      await f.engine.play();
      expect(f.primary.nativeSource?.trackId, 'b');
      expect(f.primary.paused, isFalse);
    },
  );

  test(
    'superseded load cannot confirm source before the newest load succeeds',
    () async {
      final f = _Fixture();
      addTearDown(f.close);
      await f.start();
      final barrier = Completer<void>();
      f.primary.loadBarrier = barrier;
      final loadingB = f.engine.load(_file('b'));
      await _flush();
      final loadingC = f.engine.load(_file('c'));
      final rejected = expectLater(loadingC, throwsStateError);
      final newest = f.engine.currentOccurrence!;
      f.primary.failLoadTrackId = 'c';
      barrier.complete();
      await loadingB;
      await rejected;
      expect(f.primary.nativeSource?.trackId, 'b');
      final plays = f.primary.playCalls;
      await expectLater(f.engine.play(), throwsStateError);
      expect(f.primary.playCalls, plays);
      expect(f.engine.currentOccurrence?.token, same(newest.token));
      f.primary.failLoadTrackId = null;
      await f.engine.load(_file('c'));
      await f.engine.play();
      expect(f.primary.nativeSource?.trackId, 'c');
    },
  );

  test('seek cancelling a pending replacement never raises the previous source gain', () async {
    final f = _Fixture();
    addTearDown(f.close);
    await f.start();
    f.primary.loadBarrier = Completer<void>();
    final loading = f.engine.load(_file('b'));
    await _flush();
    final gains = f.primary.gains.length;
    final seeking = f.engine.seek(const Duration(seconds: 3));
    final rejected = expectLater(seeking, throwsStateError);
    f.primary.loadBarrier!.complete();
    await loading;
    await rejected;
    await expectLater(f.engine.play(), throwsStateError);
    expect(f.primary.gains.skip(gains).every((gain) => gain == 0), isTrue);
    expect(f.primary.paused, isTrue);
  });

  test(
    'settings during native source load preserve its confirmation and playback',
    () async {
      final f = _Fixture();
      addTearDown(f.close);
      final barrier = Completer<void>();
      f.primary.loadBarrier = barrier;
      final loading = f.engine.load(_file('a'));
      await _flush();
      final occurrence = f.engine.currentOccurrence!;
      const changed = CrossfadeSettings(
        enabled: false,
        duration: Duration(seconds: 3),
      );
      final updating = f.engine.setCrossfadeSettings(changed);
      barrier.complete();
      await loading;
      await updating;
      expect(f.engine.currentOccurrence?.token, same(occurrence.token));
      expect(f.primary.nativeSource?.trackId, 'a');
      expect(f.engine.crossfadeSettings, changed);
      expect(f.primary.cancelCalls, 1);
      await f.engine.play();
      expect(f.primary.paused, isFalse);
      expect(f.primary.playCalls, 1);
      expect(f.engine.crossfadeCapability.available, isTrue);
    },
  );

  test(
    'output change during source load preserves its confirmed identity',
    () async {
      final f = _Fixture();
      addTearDown(f.close);
      final barrier = Completer<void>();
      f.primary.loadBarrier = barrier;
      final loading = f.engine.load(_file('a'));
      await _flush();
      final occurrence = f.engine.currentOccurrence!;
      final changing = f.engine.setAudioDevice('test');
      barrier.complete();
      await loading;
      await changing;
      expect(f.engine.currentOccurrence?.token, same(occurrence.token));
      expect(f.primary.nativeSource?.trackId, 'a');
      expect(f.primary.deviceId, 'test');
      await f.engine.play();
      expect(f.primary.paused, isFalse);
      expect(f.primary.playCalls, 1);
    },
  );

  test(
    'pending output changes revoke native preparation until confirmed',
    () async {
      final f = _Fixture(enabled: false);
      addTearDown(f.close);
      await f.start();
      final barrier = Completer<void>();
      f.primary.cancelBarrier = barrier;
      final changing = f.engine.setAudioDevice('test');
      expect(f.engine.successorCapability.nativeAvailable, isFalse);
      final rejected = expectLater(
        f.engine.prepareNext(f.plan()),
        throwsStateError,
      );
      barrier.complete();
      await changing;
      await rejected;
      expect(f.primary.cancelCalls, 1);
      expect(f.primary.deviceId, 'test');
      expect(f.engine.successorCapability.nativeAvailable, isTrue);
    },
  );

  test('pending settings changes reject new successor plans and preserve call order', () async {
    final f = _Fixture();
    addTearDown(f.close);
    await f.start();
    final barrier = Completer<void>();
    f.primary.cancelBarrier = barrier;
    const first = CrossfadeSettings(
      enabled: true,
      duration: Duration(seconds: 2),
    );
    const last = CrossfadeSettings(
      enabled: false,
      duration: Duration(seconds: 7),
    );
    final firstUpdate = f.engine.setCrossfadeSettings(first);
    await _flush();
    final secondUpdate = f.engine.setCrossfadeSettings(last);
    final rejected = expectLater(
      f.engine.prepareNext(f.plan()),
      throwsStateError,
    );
    expect(f.engine.successorCapability.nativeAvailable, isFalse);
    expect(f.engine.crossfadeSettings, const CrossfadeSettings(enabled: true));
    barrier.complete();
    await firstUpdate;
    await secondUpdate;
    await rejected;
    expect(f.engine.crossfadeSettings, last);
    expect(f.primary.cancelCalls, 2);
    expect(f.decks, isEmpty);
    expect(f.engine.successorCapability.nativeAvailable, isTrue);
    expect(f.primary.paused, isFalse);
  });

  test(
    'settings synchronously invalidate a standby awaiting native load',
    () async {
      final f = _Fixture();
      addTearDown(f.close);
      final barrier = Completer<void>();
      f.onCreate = (deck) => deck.loadBarrier = barrier;
      await f.start();
      final plan = f.plan();
      final preparing = f.engine.prepareNext(plan);
      final rejected = expectLater(preparing, throwsStateError);
      await _flush();
      final updating = f.engine.setCrossfadeSettings(
        const CrossfadeSettings(enabled: false),
      );
      barrier.complete();
      await rejected;
      await updating;
      expect(f.incoming.disposed, isTrue);
      expect(
        f.engine.currentOccurrence?.token,
        same(plan.fromOccurrence.token),
      );
      expect(f.primary.paused, isFalse);
      expect(f.primary.gain, 1);
    },
  );

  test(
    'settings while standby play awaits prevent late identity commit',
    () async {
      final f = _Fixture();
      addTearDown(f.close);
      final transitions = <PlaybackTransition>[];
      f.engine.transitions.listen(transitions.add);
      await f.start();
      final plan = await f.arm();
      f.incoming.playBarrier = Completer<void>();
      f.primary.emit(
        PlaybackStatus.playing,
        position: const Duration(seconds: 6),
      );
      final pumping = f.engine.pump();
      await _flush();
      final updating = f.engine.setCrossfadeSettings(
        const CrossfadeSettings(enabled: false),
      );
      f.incoming.playBarrier!.complete();
      await pumping;
      await updating;
      expect(transitions, isEmpty);
      expect(f.incoming.disposed, isTrue);
      expect(
        f.engine.currentOccurrence?.token,
        same(plan.fromOccurrence.token),
      );
      expect(f.primary.paused, isFalse);
      expect(f.primary.gain, 1);
    },
  );

  test(
    'standby loads paused at gain zero and uses exact planned occurrence',
    () async {
      final f = _Fixture();
      addTearDown(f.close);
      await f.start();
      final plan = await f.arm();
      expect(f.incoming.loaded.single.token, same(plan.toOccurrence.token));
      expect(f.incoming.gain, 0);
      expect(f.incoming.paused, isTrue);
      expect(f.primary.gain, 1);
      expect(
        f.engine.currentOccurrence?.token,
        same(plan.fromOccurrence.token),
      );
      expect(f.engine.successorCapability.nativeAvailable, isFalse);
      f.primary.emit(
        PlaybackStatus.playing,
        position: const Duration(seconds: 5),
      );
      await f.engine.pump();
      expect(f.incoming.playCalls, 0);
    },
  );

  test(
    'positive confirmed incoming gain commits before public incoming state',
    () async {
      final f = _Fixture();
      addTearDown(f.close);
      final order = <String>[];
      f.engine.transitions.listen((event) {
        expect(f.incoming.gain, greaterThan(0));
        expect(f.incoming.paused, isFalse);
        expect(event.reason, PlaybackTransitionReason.crossfadeIdentityCommit);
        order.add('commit');
      });
      f.engine.states.listen((state) {
        if (state.trackId == 'b') order.add('incoming');
      });
      final plan = await f.overlap();
      await _flush();
      expect(order.first, 'commit');
      expect(order.where((item) => item == 'commit'), hasLength(1));
      expect(f.engine.currentOccurrence?.token, same(plan.toOccurrence.token));
      expect(f.primary.paused, isFalse);
      expect(f.incoming.paused, isFalse);
      expect(f.primary.gain + f.incoming.gain, closeTo(1, 0.000001));
    },
  );

  test('wall-clock envelope progresses both real owners and emits final tail history', () async {
    final f = _Fixture();
    addTearDown(f.close);
    final ended = <OutgoingPlaybackEnded>[];
    final retired = <PlaybackOccurrence>[];
    f.engine.outgoingPlaybackEnded.listen(ended.add);
    f.engine.retiredOccurrences.listen(retired.add);
    final plan = await f.overlap();
    f.now = const Duration(seconds: 2);
    await f.engine.pump();
    expect(f.incoming.gain, closeTo(0.50625, 0.000001));
    expect(f.primary.gain, closeTo(0.49375, 0.000001));
    f.primary.emit(
      PlaybackStatus.playing,
      position: const Duration(milliseconds: 9950),
    );
    f.now = const Duration(seconds: 4);
    await f.engine.pump();
    expect(f.primary.disposed, isTrue);
    expect(f.incoming.gain, 1);
    expect(ended.single.occurrence.token, same(plan.fromOccurrence.token));
    expect(ended.single.finalPosition, const Duration(milliseconds: 9950));
    expect(ended.single.completed, isFalse);
    expect(retired.single.token, same(plan.fromOccurrence.token));
    expect(f.engine.successorCapability.nativeAvailable, isTrue);
  });

  test(
    'tail EOF is private and no third deck starts before tail retirement',
    () async {
      final f = _Fixture();
      addTearDown(f.close);
      final states = <PlaybackState>[];
      final ended = <OutgoingPlaybackEnded>[];
      f.engine.states.listen(states.add);
      f.engine.outgoingPlaybackEnded.listen(ended.add);
      final plan = await f.overlap();
      await _flush();
      states.clear();
      await expectLater(
        f.engine.prepareNext(f.plan(id: 'c')),
        throwsStateError,
      );
      expect(f.decks, hasLength(1));
      f.primary.emit(
        PlaybackStatus.completed,
        position: const Duration(seconds: 10),
      );
      await _flush();
      await f.engine.pump();
      expect(ended.single.completed, isTrue);
      expect(ended.single.occurrence.token, same(plan.fromOccurrence.token));
      expect(
        states.where((state) => state.status == PlaybackStatus.completed),
        isEmpty,
      );
      expect(f.engine.currentOccurrence?.token, same(plan.toOccurrence.token));
      await f.engine.prepareNext(f.plan(id: 'c'));
      expect(f.decks, hasLength(2));
    },
  );

  test('repeat-one uses independent occurrences and outgoing EOF cannot replace new identity', () async {
    final f = _Fixture();
    addTearDown(f.close);
    final plan = await f.overlap(id: 'a');
    expect(plan.fromOccurrence.token, isNot(same(plan.toOccurrence.token)));
    f.primary.emit(
      PlaybackStatus.completed,
      position: const Duration(seconds: 10),
    );
    await _flush();
    expect(f.engine.currentOccurrence?.token, same(plan.toOccurrence.token));
    expect(f.incoming.disposed, isFalse);
  });

  test(
    'pause freezes both decks and wall-clock envelope until resume',
    () async {
      final f = _Fixture();
      addTearDown(f.close);
      await f.overlap();
      f.now = const Duration(seconds: 1);
      await f.engine.pump();
      final gain = f.incoming.gain;
      await f.engine.pause();
      expect(f.primary.paused, isTrue);
      expect(f.incoming.paused, isTrue);
      f.now = const Duration(seconds: 9);
      await f.engine.pump();
      expect(f.incoming.gain, gain);
      await f.engine.play();
      f.now = const Duration(seconds: 10);
      await f.engine.pump();
      expect(f.incoming.gain, closeTo(gain + 0.25, 0.000001));
    },
  );

  test('mute and user volume fan out without changing fade settings', () async {
    final f = _Fixture();
    addTearDown(f.close);
    await f.overlap();
    await f.engine.setVolume(0.23);
    await f.engine.setMuted(true);
    expect([f.primary.volume, f.incoming.volume], [0.23, 0.23]);
    expect([f.primary.muted, f.incoming.muted], [true, true]);
    expect(f.engine.crossfadeSettings.duration, const Duration(seconds: 4));
    f.now = const Duration(seconds: 2);
    await f.engine.pump();
    expect(f.primary.muted && f.incoming.muted, isTrue);
  });

  test(
    'seek cuts outgoing tail once, restores B gain and retains B identity',
    () async {
      final f = _Fixture();
      addTearDown(f.close);
      final ended = <OutgoingPlaybackEnded>[];
      f.engine.outgoingPlaybackEnded.listen(ended.add);
      final plan = await f.overlap();
      await f.engine.seek(const Duration(seconds: 3));
      expect(f.primary.disposed, isTrue);
      expect(f.incoming.gain, 1);
      expect(f.incoming.state.position, const Duration(seconds: 3));
      expect(f.engine.currentOccurrence?.token, same(plan.toOccurrence.token));
      expect(ended, hasLength(1));
      expect(ended.single.completed, isFalse);
    },
  );

  test(
    'finishOutgoingPlayback records tail before shutdown and preserves B',
    () async {
      final f = _Fixture();
      addTearDown(f.close);
      final ended = <OutgoingPlaybackEnded>[];
      f.engine.outgoingPlaybackEnded.listen(ended.add);
      final plan = await f.overlap();
      await f.engine.finishOutgoingPlayback();
      expect(ended, hasLength(1));
      expect(f.engine.currentOccurrence?.token, same(plan.toOccurrence.token));
      expect(f.incoming.disposed, isFalse);
      expect(f.incoming.gain, 1);
    },
  );

  test(
    'cancelling committed plan cannot reverse the public incoming item',
    () async {
      final f = _Fixture();
      addTearDown(f.close);
      final plan = await f.overlap();
      await f.engine.cancelPreparedNext(plan.planToken);
      expect(f.engine.currentOccurrence?.token, same(plan.toOccurrence.token));
      expect(f.primary.disposed, isFalse);
      expect(f.incoming.disposed, isFalse);
    },
  );

  test(
    'late standby load is invalidated synchronously and then disposed',
    () async {
      final f = _Fixture();
      addTearDown(f.close);
      final barrier = Completer<void>();
      f.onCreate = (deck) {
        deck.loadBarrier = barrier;
      };
      await f.start();
      final plan = f.plan();
      final preparing = f.engine.prepareNext(plan);
      final rejected = expectLater(preparing, throwsStateError);
      await _flush();
      final cancelling = f.engine.cancelPreparedNext(plan.planToken);
      barrier.complete();
      await rejected;
      await cancelling;
      expect(f.incoming.disposed, isTrue);
      expect(
        f.engine.currentOccurrence?.token,
        same(plan.fromOccurrence.token),
      );
      expect(f.primary.gain, 1);
    },
  );

  test(
    'unconfirmed start times out without fading or consuming outgoing item',
    () async {
      final f = _Fixture(startTimeout: const Duration(milliseconds: 15));
      addTearDown(f.close);
      await f.start();
      final plan = await f.arm();
      f.incoming.emitPlaying = false;
      f.primary.emit(
        PlaybackStatus.playing,
        position: const Duration(seconds: 6),
      );
      await f.engine.pump();
      expect(f.incoming.disposed, isTrue);
      expect(f.primary.gain, 1);
      expect(f.primary.paused, isFalse);
      expect(
        f.engine.currentOccurrence?.token,
        same(plan.fromOccurrence.token),
      );
    },
  );

  test(
    'pause while standby play is pending never commits or raises standby gain',
    () async {
      final f = _Fixture();
      addTearDown(f.close);
      await f.start();
      final plan = await f.arm();
      f.incoming.playBarrier = Completer<void>();
      f.primary.emit(
        PlaybackStatus.playing,
        position: const Duration(seconds: 6),
      );
      final pumping = f.engine.pump();
      await _flush();
      final pausing = f.engine.pause();
      expect(f.primary.paused, isTrue);
      f.incoming.playBarrier!.complete();
      await pumping;
      await pausing;
      expect(f.incoming.gains.every((gain) => gain <= 0.01), isTrue);
      expect(f.incoming.disposed, isTrue);
      expect(
        f.engine.currentOccurrence?.token,
        same(plan.fromOccurrence.token),
      );
    },
  );

  test('incoming error after commit stops tail and never restores outgoing identity', () async {
    final f = _Fixture();
    addTearDown(f.close);
    final plan = await f.overlap();
    f.incoming.emit(PlaybackStatus.error);
    await _flush();
    await f.engine.pump();
    expect(f.primary.disposed, isTrue);
    expect(f.engine.currentOccurrence?.token, same(plan.toOccurrence.token));
    expect(f.incoming.paused, isTrue);
  });

  test('gain pulses coalesce while a native setter is pending', () async {
    final f = _Fixture();
    addTearDown(f.close);
    await f.overlap();
    f.incoming.gainBarrier = Completer<void>();
    f.now = const Duration(seconds: 1);
    final first = f.engine.pump();
    final others = [for (var i = 0; i < 30; i++) f.engine.pump()];
    expect(others.every((future) => identical(future, first)), isTrue);
    await _flush();
    final oldGainCount = f.primary.gains.length;
    final pausing = f.engine.pause();
    f.incoming.gainBarrier!.complete();
    await first;
    await pausing;
    expect(f.primary.gains, hasLength(oldGainCount));
    expect(f.primary.paused && f.incoming.paused, isTrue);
  });

  test(
    'failed standby disposal quarantines owner and prevents third player',
    () async {
      final f = _Fixture();
      addTearDown(f.close);
      final retired = <PlaybackOccurrence>[];
      f.engine.retiredOccurrences.listen(retired.add);
      await f.start();
      final plan = await f.arm();
      f.incoming.failDispose = true;
      await expectLater(
        f.engine.cancelPreparedNext(plan.planToken),
        throwsStateError,
      );
      expect(retired, isEmpty);
      expect(f.engine.successorCapability.nativeAvailable, isFalse);
      await expectLater(
        f.engine.prepareNext(f.plan(id: 'c')),
        throwsStateError,
      );
      expect(f.decks, hasLength(1));
      expect(f.primary.paused && f.incoming.paused, isTrue);
      f.incoming.failDispose = false;
      await f.engine.dispose();
      expect(
        retired.any((item) => identical(item.token, plan.toOccurrence.token)),
        isTrue,
      );
    },
  );

  test('global dispose attempts both owners, emits no false retirement and retries failure', () async {
    final f = _Fixture();
    addTearDown(f.close);
    final retired = <PlaybackOccurrence>[];
    f.engine.retiredOccurrences.listen(retired.add);
    await f.start();
    final plan = await f.arm();
    f.primary.failDispose = true;
    await expectLater(f.engine.dispose(), throwsStateError);
    expect(f.incoming.disposed, isTrue);
    expect(f.primary.disposed, isFalse);
    expect(
      retired.map((item) => item.token),
      contains(same(plan.toOccurrence.token)),
    );
    expect(
      retired.any((item) => identical(item.token, plan.fromOccurrence.token)),
      isFalse,
    );
    f.primary.failDispose = false;
    await f.engine.dispose();
    expect(f.primary.disposed, isTrue);
  });

  test(
    'rate uses wall time and rolls both decks back after partial failure',
    () async {
      final f = _Fixture();
      addTearDown(f.close);
      await f.start();
      await f.engine.setPlaybackRate(2);
      final plan = await f.arm();
      expect(f.incoming.rate, 2);
      f.primary.emit(
        PlaybackStatus.playing,
        position: const Duration(seconds: 3),
      );
      await f.engine.pump();
      expect(f.engine.currentOccurrence?.token, same(plan.toOccurrence.token));
      f.primary.failRate = true;
      await expectLater(f.engine.setPlaybackRate(1.5), throwsStateError);
      expect(f.engine.playbackRate, 2);
      // Failed rollback to a previously nondefault value is unknown and pauses.
      expect(f.primary.paused && f.incoming.paused, isTrue);
    },
  );

  test(
    'selected output is verified and carried into standby before load',
    () async {
      final f = _Fixture();
      addTearDown(f.close);
      await f.start();
      await f.engine.setAudioDevice('test');
      await f.arm();
      expect(f.incoming.deviceId, 'test');
      await f.engine.cancelPreparedNext();
      f.primary.rejectDevice = true;
      await expectLater(f.engine.setAudioDevice('auto'), throwsStateError);
      await expectLater(
        f.engine.setAudioDevice('missing'),
        throwsArgumentError,
      );
    },
  );

  test(
    'configuration failure disposes silent candidate without interrupting A',
    () async {
      _Deck? primary;
      final f = _Fixture(
        configure: (deck) async {
          if (!identical(deck, primary)) throw StateError('settings rejected');
        },
      );
      primary = f.primary;
      addTearDown(f.close);
      await f.start();
      await expectLater(f.engine.prepareNext(f.plan()), throwsStateError);
      expect(f.incoming.disposed, isTrue);
      expect(f.primary.paused, isFalse);
      expect(f.primary.gain, 1);
    },
  );
}
