import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/features/library/data/android_saf_library.dart';
import 'package:tuneberth/features/playback/data/crossfade_playback_engine.dart';
import 'package:tuneberth/features/playback/data/saf_playback_engine.dart';
import 'package:tuneberth/features/playback/domain/crossfade_control.dart';
import 'package:tuneberth/features/playback/domain/playback_engine.dart';
import 'package:tuneberth/features/playback/domain/playback_source.dart';
import 'package:tuneberth/features/playback/domain/playback_transition.dart';

const _channel = MethodChannel(AndroidSafLibrary.channelName);

PlaybackSource _document(String id, {String? uri}) => PlaybackSource(
  trackId: id,
  uri: Uri.parse(uri ?? 'content://provider/tree/music/document/$id'),
);

PlaybackSource _file(String id) => PlaybackSource(
  trackId: id,
  uri: Uri.file(Platform.isWindows ? 'C:/music/$id.wav' : '/music/$id.wav'),
);

/// This seam models native ownership acknowledgement, not decoder readiness.
/// A load/stop reply does not retire earlier readers; only explicit retirement
/// or successful owning disposal may do so.
final class _Deck implements CrossfadeDeck {
  final stateEvents = StreamController<PlaybackState>.broadcast(sync: true);
  final transitionEvents = StreamController<PlaybackTransition>.broadcast(
    sync: true,
  );
  final retirementEvents = StreamController<PlaybackOccurrence>.broadcast(
    sync: true,
  );
  final loadedSources = <PlaybackSource>[];
  final loadedOccurrences = <PlaybackOccurrence>[];
  final gains = <double>[];
  PlaybackOccurrence? occurrence;
  PlaybackState state = const PlaybackState(status: PlaybackStatus.idle);
  bool disposed = false;
  bool failLoad = false;
  bool failDispose = false;
  int failGainCount = 0;
  int disposeCalls = 0;
  int playCalls = 0;
  double gain = 1;
  double rate = 1;
  bool muted = false;
  double volume = 0.7;
  String device = 'auto';
  Completer<void>? loadGate;
  Completer<void>? disposeGate;

  @override
  Stream<PlaybackState> get states => stateEvents.stream;
  @override
  Stream<PlaybackTransition> get transitions => transitionEvents.stream;
  @override
  Stream<PlaybackOccurrence> get retiredOccurrences => retirementEvents.stream;
  @override
  PlaybackOccurrence? get currentOccurrence => occurrence;
  @override
  PlaybackState get lastPlaybackState => state;
  @override
  bool get transitionGainConfirmed => true;
  @override
  bool get supportsPlaybackRate => true;
  @override
  double get playbackRate => rate;
  @override
  SuccessorCapability get successorCapability => SuccessorCapability(
    nativeAvailable: occurrence != null && !disposed,
    supportsFileDescriptors: true,
    supportsHttpSources: true,
  );

  void emit(PlaybackStatus status, {Duration? position}) {
    if (disposed) return;
    state = PlaybackState(
      status: status,
      trackId: occurrence?.trackId,
      occurrenceToken: occurrence?.token,
      position: position ?? state.position,
      duration: const Duration(seconds: 10),
      playbackRate: rate,
    );
    stateEvents.add(state);
  }

  void retire(PlaybackOccurrence reader) => retirementEvents.add(reader);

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
    loadedSources.add(source);
    loadedOccurrences.add(value);
    await loadGate?.future;
    if (failLoad) throw StateError('Native load did not acknowledge');
    emit(PlaybackStatus.paused, position: position);
  }

  @override
  Future<void> play() async {
    playCalls++;
    emit(PlaybackStatus.playing);
  }

  @override
  Future<void> pause() async {
    if (occurrence != null) emit(PlaybackStatus.paused);
  }

  @override
  Future<void> seek(Duration position) async =>
      emit(state.status, position: position);
  @override
  Future<void> stop() async {
    // Stop acknowledgement alone cannot prove that any FD reader has closed.
    if (occurrence != null) emit(PlaybackStatus.idle);
  }

  @override
  Future<void> setTransitionGain(double value) async {
    if (failGainCount > 0) {
      failGainCount--;
      throw StateError('Native gain did not acknowledge');
    }
    gain = value;
    gains.add(value);
  }

  @override
  Future<void> setPlaybackRate(double value) async => rate = value;
  @override
  Future<void> setVolume(double value) async => volume = value;
  @override
  Future<void> setMuted(bool value) async => muted = value;
  @override
  Future<void> setAudioDevice(String value) async => device = value;
  @override
  Future<String> readAudioDeviceId() async => device;
  @override
  Future<List<AudioOutputDeviceInfo>> listAudioDevices() async => const [];
  @override
  Future<PreparedSuccessor> prepareNext(SuccessorPlan plan) async =>
      PreparedSuccessor(
        planToken: plan.planToken,
        level: SuccessorPreparationLevel.nativeQueued,
      );
  @override
  Future<void> cancelPreparedNext([Object? planToken]) async {}
  @override
  Future<void> dispose() async {
    disposeCalls++;
    await disposeGate?.future;
    if (failDispose) throw StateError('Native destruction did not acknowledge');
    if (disposed) return;
    disposed = true;
    await stateEvents.close();
    await transitionEvents.close();
    await retirementEvents.close();
  }

  void releaseGates() {
    for (final gate in [loadGate, disposeGate]) {
      if (gate != null && !gate.isCompleted) gate.complete();
    }
  }
}

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  late _Deck primary;
  late List<_Deck> standbys;
  late CrossfadePlaybackEngine aggregate;
  late AndroidSafLibrary library;
  late SafPlaybackEngine wrapper;
  late List<String> openedUris;
  late List<String> released;
  late List<OutgoingPlaybackEnded> ended;
  late List<PlaybackTransition> committed;
  late Set<String> nonSeekable;
  late Map<String, int> releaseFailures;
  Future<void> Function(_Deck)? configure;
  Future<void> Function(String)? beforeOpen;
  void Function(_Deck)? onCreate;
  var sequence = 0;
  var elapsed = Duration.zero;

  Future<void> until(bool Function() condition) async {
    for (var attempt = 0; attempt < 500 && !condition(); attempt++) {
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
    expect(
      condition(),
      isTrue,
      reason: 'The real SAF/aggregate operation did not settle',
    );
  }

  Future<void> settle() => Future<void>.delayed(Duration.zero);

  SuccessorPlan plan(String id, {PlaybackSource? source}) => SuccessorPlan(
    planToken: Object(),
    fromOccurrence: wrapper.currentOccurrence!,
    toOccurrence: PlaybackOccurrence(trackId: id),
    source: source ?? _document(id),
    strategy: SuccessorTransitionStrategy.crossfade,
    crossfadeDuration: const Duration(seconds: 4),
  );

  Future<void> start(PlaybackSource source) async {
    await wrapper.load(source);
    await wrapper.play();
    expect(wrapper.crossfadeCapability.available, isTrue);
  }

  Future<SuccessorPlan> overlap(String id, {PlaybackSource? source}) async {
    final next = plan(id, source: source);
    final prepared = await wrapper.prepareNext(next);
    expect(prepared.level, SuccessorPreparationLevel.nativeQueued);
    expect(standbys.single.state.status, PlaybackStatus.paused);
    primary.emit(PlaybackStatus.playing, position: const Duration(seconds: 6));
    await aggregate.pump();
    expect(wrapper.currentOccurrence?.token, same(next.toOccurrence.token));
    expect(
      committed.single.reason,
      PlaybackTransitionReason.crossfadeIdentityCommit,
    );
    return next;
  }

  setUp(() {
    primary = _Deck();
    standbys = [];
    openedUris = [];
    released = [];
    ended = [];
    committed = [];
    nonSeekable = {};
    releaseFailures = {};
    configure = null;
    beforeOpen = null;
    onCreate = null;
    sequence = 0;
    elapsed = Duration.zero;
    binding.defaultBinaryMessenger.setMockMethodCallHandler(_channel, (
      call,
    ) async {
      final args = call.arguments as Map;
      if (call.method == 'openPlayback') {
        final uri = args['documentUri'] as String;
        openedUris.add(uri);
        final number = ++sequence;
        await beforeOpen?.call(uri);
        return {
          'leaseId': 'lease-$number',
          'uri': 'fd://${100 + number}',
          'seekable': !nonSeekable.contains(uri),
        };
      }
      if (call.method == 'releasePlayback') {
        final id = args['leaseId'] as String;
        final failures = releaseFailures[id] ?? 0;
        if (failures > 0) {
          releaseFailures[id] = failures - 1;
          throw PlatformException(code: 'READ_FAILED');
        }
        released.add(id);
      }
      return null;
    });
    aggregate = CrossfadePlaybackEngine(
      primary: primary,
      createStandby: () {
        final deck = _Deck();
        standbys.add(deck);
        onCreate?.call(deck);
        return deck;
      },
      configureDeck: (deck) async => configure?.call(deck as _Deck),
      runWhenSettingsConfirmed: (operation) => operation(),
      settings: const CrossfadeSettings(enabled: true),
      outputCapability: const CrossfadeCapability(
        available: true,
        supportsFileDescriptors: true,
        supportsHttpSources: true,
      ),
      automaticTick: false,
      elapsed: () => elapsed,
    );
    aggregate.outgoingPlaybackEnded.listen(ended.add);
    aggregate.transitions.listen(committed.add);
    library = AndroidSafLibrary();
    wrapper = SafPlaybackEngine(engine: aggregate, library: library);
  });

  tearDown(() async {
    configure = null;
    beforeOpen = null;
    releaseFailures.clear();
    for (final deck in [primary, ...standbys]) {
      deck.failLoad = false;
      deck.failDispose = false;
      deck.failGainCount = 0;
      deck.releaseGates();
    }
    await wrapper.dispose();
    await library.dispose();
    binding.defaultBinaryMessenger.setMockMethodCallHandler(_channel, null);
  });

  test('initial silent configuration failure releases a descriptor never handed to the primary', () async {
    configure = (_) async => throw StateError('Settings did not acknowledge');
    await expectLater(wrapper.load(_document('a')), throwsStateError);
    await until(() => released.contains('lease-1'));
    expect(primary.loadedSources, isEmpty);
  });

  test(
    'replacement gain failure retires only the unhanded new descriptor',
    () async {
      await start(_document('a'));
      final original = wrapper.currentOccurrence!;
      primary.failGainCount = 1;
      await expectLater(wrapper.load(_document('b')), throwsStateError);
      await until(() => released.contains('lease-2'));
      expect(primary.loadedSources, hasLength(1));
      expect(released, isNot(contains('lease-1')));
      primary.retire(original);
      await until(() => released.contains('lease-1'));
    },
  );

  test('candidate settings rejection releases its unhanded FD without retiring current audio', () async {
    await start(_document('a'));
    configure = (deck) async {
      if (!identical(deck, primary)) {
        throw StateError('Standby settings did not acknowledge');
      }
    };
    await expectLater(wrapper.prepareNext(plan('b')), throwsStateError);
    await until(() => released.contains('lease-2'));
    expect(standbys.single.loadedSources, isEmpty);
    expect(primary.disposed, isFalse);
    expect(released, isNot(contains('lease-1')));
  });

  test(
    'unhanded FD can retire while failed standby disposal remains quarantined',
    () async {
      await start(_document('a'));
      onCreate = (deck) => deck.failDispose = true;
      configure = (deck) async {
        if (!identical(deck, primary)) {
          throw StateError('Standby configuration failed');
        }
      };
      await expectLater(wrapper.prepareNext(plan('b')), throwsStateError);
      await until(() => released.contains('lease-2'));
      expect(standbys.single.loadedSources, isEmpty);
      expect(standbys.single.disposed, isFalse);
      expect(released, isNot(contains('lease-1')));
      expect(wrapper.successorCapability.nativeAvailable, isFalse);
    },
  );

  test('cancel during silent setup closes the exact candidate before releasing its FD', () async {
    await start(_document('a'));
    final entered = Completer<void>();
    final ready = Completer<void>();
    configure = (deck) async {
      if (!identical(deck, primary)) {
        entered.complete();
        await ready.future;
      }
    };
    final next = plan('b');
    final preparing = wrapper.prepareNext(next);
    final rejected = expectLater(preparing, throwsStateError);
    await entered.future;
    final cancel = wrapper.cancelPreparedNext(next.planToken);
    expect(released, isEmpty);
    ready.complete();
    await rejected;
    await cancel;
    await until(() => released.contains('lease-2'));
    expect(standbys.single.loadedSources, isEmpty);
    expect(standbys.single.disposed, isTrue);
    expect(released, isNot(contains('lease-1')));
  });

  test('cancel while opening a provider releases the later lease before any deck handoff', () async {
    await start(_document('a'));
    final entered = Completer<void>();
    final ready = Completer<void>();
    beforeOpen = (uri) async {
      if (uri.endsWith('/b')) {
        entered.complete();
        await ready.future;
      }
    };
    final next = plan('b');
    final rejected = expectLater(wrapper.prepareNext(next), throwsStateError);
    await entered.future;
    await wrapper.cancelPreparedNext(next.planToken);
    ready.complete();
    await rejected;
    await until(() => released.contains('lease-2'));
    expect(standbys, isEmpty);
    expect(released, isNot(contains('lease-1')));
  });

  test(
    'failed native load and failed destruction retain a handed candidate FD',
    () async {
      await start(_document('a'));
      onCreate = (deck) {
        deck.failLoad = true;
        deck.failDispose = true;
      };
      await expectLater(wrapper.prepareNext(plan('b')), throwsStateError);
      await settle();
      expect(standbys.single.loadedSources.single.uri, Uri.parse('fd://102'));
      expect(released, isEmpty);
      expect(wrapper.crossfadeCapability.available, isFalse);
      standbys.single.failDispose = false;
      await wrapper.dispose();
      expect(released, containsAll(['lease-1', 'lease-2']));
    },
  );

  test(
    'cancelling an already handed paused candidate waits for owning disposal',
    () async {
      await start(_document('a'));
      final next = plan('b');
      await wrapper.prepareNext(next);
      final closed = Completer<void>();
      standbys.single.disposeGate = closed;
      final cancel = wrapper.cancelPreparedNext(next.planToken);
      await until(() => standbys.single.disposeCalls > 0);
      expect(released, isEmpty);
      closed.complete();
      await cancel;
      await until(() => released.contains('lease-2'));
      expect(released, isNot(contains('lease-1')));
    },
  );

  test('repeated document uses independent occurrences and leases through its outgoing tail', () async {
    final source = _document('a');
    await start(source);
    final next = await overlap('a', source: source);
    expect(openedUris, [source.uri.toString(), source.uri.toString()]);
    expect(primary.loadedSources.single.uri, Uri.parse('fd://101'));
    expect(standbys.single.loadedSources.single.uri, Uri.parse('fd://102'));
    expect(released, isEmpty);
    expect(ended, isEmpty);
    elapsed = const Duration(seconds: 4);
    await aggregate.pump();
    await until(() => released.contains('lease-1'));
    expect(released, isNot(contains('lease-2')));
    expect(ended.single.occurrence.token, same(next.fromOccurrence.token));
    expect(wrapper.currentOccurrence?.token, same(next.toOccurrence.token));
  });

  test('native reader retirement can free the old FD before decoded tail history ends', () async {
    await start(_document('a'));
    final next = await overlap('b');
    primary.retire(next.fromOccurrence);
    await until(() => released.contains('lease-1'));
    expect(ended, isEmpty);
    expect(primary.disposed, isFalse);
    expect(released, isNot(contains('lease-2')));
    elapsed = const Duration(seconds: 4);
    await aggregate.pump();
    expect(ended.single.occurrence.token, same(next.fromOccurrence.token));
    expect(released.where((value) => value == 'lease-1'), hasLength(1));
  });

  test('pause and seek preserve incoming identity and retire only the outgoing tail', () async {
    await start(_document('a'));
    final next = await overlap('b');
    primary.emit(PlaybackStatus.playing, position: const Duration(seconds: 7));
    await wrapper.pause();
    expect(primary.state.status, PlaybackStatus.paused);
    expect(standbys.single.state.status, PlaybackStatus.paused);
    expect(released, isEmpty);
    elapsed = const Duration(seconds: 30);
    await aggregate.pump();
    expect(released, isEmpty);
    await wrapper.play();
    await wrapper.seek(const Duration(seconds: 2));
    await until(() => released.contains('lease-1'));
    expect(wrapper.currentOccurrence?.token, same(next.toOccurrence.token));
    expect(standbys.single.state.position, const Duration(seconds: 2));
    expect(standbys.single.gain, 1);
    expect(ended.single.finalPosition, const Duration(seconds: 7));
    expect(released, isNot(contains('lease-2')));
  });

  test('failed tail destruction keeps leases and history pending until exact disposal retry', () async {
    await start(_document('a'));
    final next = await overlap('b');
    primary.failDispose = true;
    await expectLater(wrapper.finishOutgoingPlayback(), throwsStateError);
    expect(released, isEmpty);
    expect(ended, isEmpty);
    expect(wrapper.currentOccurrence?.token, same(next.toOccurrence.token));
    await expectLater(wrapper.dispose(), throwsStateError);
    expect(released, isEmpty);
    primary.failDispose = false;
    await wrapper.dispose();
    expect(released, containsAll(['lease-1', 'lease-2']));
    expect(ended.single.occurrence.token, same(next.fromOccurrence.token));
  });

  test('a non-seekable current document cannot advertise crossfade', () async {
    final source = _document('pipe');
    nonSeekable.add(source.uri.toString());
    await wrapper.load(source);
    await wrapper.play();
    expect(wrapper.crossfadeCapability.available, isFalse);
    expect(wrapper.successorCapability.nativeAvailable, isFalse);
    await expectLater(
      wrapper.prepareNext(plan('b', source: _file('b'))),
      throwsStateError,
    );
    expect(standbys, isEmpty);
    expect(openedUris, hasLength(1));
  });

  test('a non-seekable incoming document releases its lease before any deck receives it', () async {
    await start(_document('a'));
    final original = wrapper.currentOccurrence!;
    final source = _document('pipe');
    nonSeekable.add(source.uri.toString());
    await expectLater(
      wrapper.prepareNext(plan('pipe', source: source)),
      throwsUnsupportedError,
    );
    expect(standbys, isEmpty);
    expect(released, ['lease-2']);
    expect(wrapper.currentOccurrence?.token, same(original.token));
    expect(primary.state.status, PlaybackStatus.playing);
    expect(wrapper.crossfadeCapability.available, isTrue);
  });

  test('a failed primary native load retains its handed FD until reader retirement', () async {
    primary.failLoad = true;
    await expectLater(wrapper.load(_document('a')), throwsStateError);
    expect(primary.loadedSources.single.uri, Uri.parse('fd://101'));
    expect(released, isEmpty);
    primary.retire(primary.loadedOccurrences.single);
    await until(() => released.contains('lease-1'));
    expect(released, ['lease-1']);
  });

  test(
    'an invalid plan cannot retire or reopen the active document occurrence',
    () async {
      await start(_document('a'));
      final original = wrapper.currentOccurrence!;
      final invalid = SuccessorPlan(
        planToken: Object(),
        fromOccurrence: original,
        toOccurrence: original,
        source: _document('a'),
        strategy: SuccessorTransitionStrategy.crossfade,
      );
      await expectLater(wrapper.prepareNext(invalid), throwsStateError);
      expect(openedUris, hasLength(1));
      expect(released, isEmpty);
      expect(standbys, isEmpty);
      expect(wrapper.currentOccurrence?.token, same(original.token));
    },
  );

  test('file to document admits the standby FD before any unloaded native queue is available', () async {
    await start(_file('a'));
    final next = await overlap('b');
    expect(openedUris, [_document('b').uri.toString()]);
    expect(standbys.single.loadedSources.single.uri, Uri.parse('fd://101'));
    elapsed = const Duration(seconds: 4);
    await aggregate.pump();
    expect(released, isEmpty);
    expect(wrapper.currentOccurrence?.token, same(next.toOccurrence.token));
  });

  test(
    'document to file keeps the document loan until its tail really retires',
    () async {
      await start(_document('a'));
      final next = await overlap('b', source: _file('b'));
      expect(openedUris, hasLength(1));
      expect(released, isEmpty);
      elapsed = const Duration(seconds: 4);
      await aggregate.pump();
      await until(() => released.contains('lease-1'));
      expect(wrapper.currentOccurrence?.token, same(next.toOccurrence.token));
      expect(ended.single.occurrence.token, same(next.fromOccurrence.token));
    },
  );

  test('retired lease release failure is retryable without destroying the incoming owner', () async {
    await start(_document('a'));
    final next = await overlap('b');
    releaseFailures['lease-1'] = 1;
    elapsed = const Duration(seconds: 4);
    await aggregate.pump();
    await settle();
    expect(released, isNot(contains('lease-1')));
    expect(wrapper.crossfadeCapability.available, isFalse);
    expect(standbys.single.disposed, isFalse);
    expect(wrapper.currentOccurrence?.token, same(next.toOccurrence.token));
    await wrapper.dispose();
    expect(released, containsAll(['lease-1', 'lease-2']));
  });
}
