import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/app/app_dependencies.dart';
import 'package:tuneberth/features/library/data/android_saf_library.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/playback/data/audio_focus_playback_engine.dart';
import 'package:tuneberth/features/playback/data/saf_playback_engine.dart';
import 'package:tuneberth/features/playback/domain/audio_focus_session.dart';
import 'package:tuneberth/features/playback/domain/crossfade_control.dart';
import 'package:tuneberth/features/playback/domain/playback_engine.dart';
import 'package:tuneberth/features/playback/domain/playback_source.dart';
import 'package:tuneberth/features/playback/domain/playback_transition.dart';

PlaybackSource _fileSource(String id) =>
    PlaybackSource(trackId: id, uri: Uri.file('/music/$id.flac'));

SuccessorPlan _plan(
  PlaybackOccurrence from,
  String nextId, {
  PlaybackSource? source,
}) => SuccessorPlan(
  planToken: Object(),
  fromOccurrence: from,
  toOccurrence: PlaybackOccurrence(trackId: nextId),
  source: source ?? _fileSource(nextId),
);

Future<void> _until(bool Function() predicate) async {
  for (var attempt = 0; attempt < 300 && !predicate(); attempt++) {
    await Future<void>.delayed(const Duration(milliseconds: 1));
  }
  expect(predicate(), isTrue, reason: 'wrapper operation did not complete');
}

Future<void> _settle() => Future<void>.delayed(Duration.zero);

final class _Focus implements AudioFocusSession {
  final interruptionEvents = StreamController<AudioFocusInterruption>.broadcast(
    sync: true,
  );
  final noisyEvents = StreamController<void>.broadcast(sync: true);
  int requests = 0;
  int abandons = 0;
  bool active = false;

  @override
  Stream<AudioFocusInterruption> get interruptions => interruptionEvents.stream;
  @override
  Stream<void> get becomingNoisy => noisyEvents.stream;

  @override
  Future<bool> requestFocus() async {
    requests++;
    active = true;
    return true;
  }

  @override
  Future<void> abandonFocus() async {
    abandons++;
    active = false;
  }

  void interrupt({required bool begin, bool canResume = true}) =>
      interruptionEvents.add(
        AudioFocusInterruption(begin: begin, canResume: canResume),
      );

  Future<void> close() async {
    await interruptionEvents.close();
    await noisyEvents.close();
  }
}

/// A native boundary with synchronous identity commits and separately gated
/// settings/cleanup, so tests can hold a wrapper's queue at an actual await.
final class _NativeEngine
    implements
        PlaybackEngine,
        PlaybackRateControl,
        SuccessorPlaybackControl,
        CrossfadeControl {
  final stateEvents = StreamController<PlaybackState>.broadcast();
  final identityEvents = StreamController<PlaybackTransition>.broadcast(
    sync: true,
  );
  final calls = <String>[];
  final loaded = <PlaybackSource>[];
  final preparations = <SuccessorPlan>[];
  final cancellations = <Object?>[];
  final tailEvents = StreamController<OutgoingPlaybackEnded>.broadcast(
    sync: true,
  );
  @override
  CrossfadeSettings crossfadeSettings = const CrossfadeSettings();
  @override
  CrossfadeCapability get crossfadeCapability =>
      const CrossfadeCapability(available: true);
  @override
  Duration get successorPreparationLeadTime => const Duration(seconds: 17);
  @override
  Stream<OutgoingPlaybackEnded> get outgoingPlaybackEnded => tailEvents.stream;
  @override
  Future<void> setCrossfadeSettings(CrossfadeSettings settings) async {
    crossfadeSettings = settings;
  }

  @override
  Future<void> finishOutgoingPlayback() async => calls.add('finishTail');
  PlaybackState state = const PlaybackState(status: PlaybackStatus.idle);
  PlaybackOccurrence? occurrence;
  SuccessorPlan? prepared;
  Completer<void>? rateGate;
  Completer<void>? rateEntered;
  Completer<void>? cleanupGate;
  bool tagOccurrences = false;
  double rate = 1;
  int plays = 0;
  int pauses = 0;
  int stops = 0;

  @override
  Stream<PlaybackState> get states => stateEvents.stream;
  @override
  Stream<PlaybackTransition> get transitions => identityEvents.stream;
  @override
  PlaybackOccurrence? get currentOccurrence => occurrence;
  @override
  SuccessorCapability get successorCapability =>
      const SuccessorCapability(nativeAvailable: true);

  void emit(PlaybackState value) {
    if (tagOccurrences) {
      value = value.copyWith(occurrenceToken: occurrence?.token);
    }
    state = value;
    stateEvents.add(value);
  }

  PlaybackTransition commit() {
    final plan = prepared!;
    prepared = null;
    occurrence = plan.toOccurrence;
    final transition = PlaybackTransition(
      planToken: plan.planToken,
      fromOccurrence: plan.fromOccurrence,
      toOccurrence: plan.toOccurrence,
      incomingPosition: const Duration(seconds: 2),
      outgoingFinalPosition: const Duration(seconds: 60),
    );
    identityEvents.add(transition);
    emit(
      PlaybackState(
        status: PlaybackStatus.playing,
        trackId: plan.toOccurrence.trackId,
        position: transition.incomingPosition,
        duration: const Duration(seconds: 60),
      ),
    );
    return transition;
  }

  void blockRate() {
    rateGate = Completer<void>();
    rateEntered = Completer<void>();
  }

  void releaseGates() {
    for (final gate in [rateGate, cleanupGate]) {
      if (gate != null && !gate.isCompleted) gate.complete();
    }
  }

  @override
  Future<PreparedSuccessor> prepareNext(SuccessorPlan plan) async {
    preparations.add(plan);
    prepared = plan;
    return PreparedSuccessor(
      planToken: plan.planToken,
      level: SuccessorPreparationLevel.nativeQueued,
    );
  }

  @override
  Future<void> cancelPreparedNext([Object? planToken]) {
    cancellations.add(planToken);
    if (planToken == null || identical(planToken, prepared?.planToken)) {
      prepared = null;
    }
    return cleanupGate?.future ?? Future<void>.value();
  }

  @override
  Future<void> load(
    PlaybackSource source, {
    Duration position = Duration.zero,
  }) async {
    loaded.add(source);
    occurrence = PlaybackOccurrence(trackId: source.trackId);
    emit(
      PlaybackState(
        status: PlaybackStatus.paused,
        trackId: source.trackId,
        position: position,
        duration: const Duration(seconds: 60),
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
  Future<void> stop() async {
    stops++;
    calls.add('stop');
    occurrence = null;
    emit(const PlaybackState(status: PlaybackStatus.idle));
  }

  @override
  Future<void> seek(Duration position) async =>
      emit(state.copyWith(position: position));
  @override
  Future<void> setVolume(double volume) async {}
  @override
  Future<void> setMuted(bool muted) async {}
  @override
  Future<List<AudioOutputDeviceInfo>> listAudioDevices() async => const [];
  @override
  Future<void> setAudioDevice(String deviceId) async {}
  @override
  bool get supportsPlaybackRate => true;
  @override
  double get playbackRate => rate;
  @override
  Future<void> setPlaybackRate(double value) async {
    if (rateEntered case final entered? when !entered.isCompleted) {
      entered.complete();
    }
    await rateGate?.future;
    rate = value;
  }

  @override
  Future<void> dispose() async {
    await stateEvents.close();
    await identityEvents.close();
    await tailEvents.close();
  }
}

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();

  group('audio focus successor', () {
    late _NativeEngine native;
    late _Focus focus;
    late AudioFocusPlaybackEngine wrapper;

    setUp(() {
      native = _NativeEngine();
      focus = _Focus();
      wrapper = AudioFocusPlaybackEngine(engine: native, session: focus);
    });

    tearDown(() async {
      native.releaseGates();
      await wrapper.dispose();
      await focus.close();
    });

    Future<SuccessorPlan> start() async {
      await wrapper.load(_fileSource('first'));
      await wrapper.play();
      final plan = _plan(wrapper.currentOccurrence!, 'second');
      await wrapper.prepareNext(plan);
      await _settle();
      return plan;
    }

    test(
      'crossfade controls and tail history pass through the one focus owner',
      () async {
        await start();
        const settings = CrossfadeSettings(
          enabled: true,
          duration: Duration(seconds: 6),
        );
        await wrapper.setCrossfadeSettings(settings);
        expect(wrapper.crossfadeSettings, same(settings));
        expect(wrapper.crossfadeCapability.available, isTrue);
        expect(
          wrapper.successorPreparationLeadTime,
          const Duration(seconds: 17),
        );
        final event = OutgoingPlaybackEnded(
          occurrence: wrapper.currentOccurrence!,
          finalPosition: const Duration(seconds: 57),
          completed: false,
        );
        final received = <OutgoingPlaybackEnded>[];
        final subscription = wrapper.outgoingPlaybackEnded.listen(received.add);
        addTearDown(subscription.cancel);
        native.tailEvents.add(event);
        expect(received, [same(event)]);
        expect(focus.requests, 1);
        expect(focus.abandons, 0);
        expect(wrapper.currentOccurrence, same(event.occurrence));
        await wrapper.finishOutgoingPlayback();
        expect(native.calls, contains('finishTail'));
        expect(focus.active, isTrue);
      },
    );

    for (final command in ['interruption', 'noisy', 'pause', 'stop']) {
      test(
        '$command revokes synchronously while the intent queue is blocked',
        () async {
          await start();
          native.blockRate();
          final setting = wrapper.setPlaybackRate(1.25);
          await native.rateEntered!.future;
          native.cleanupGate = Completer<void>();
          final cancellations = native.cancellations.length;
          Future<void>? stopping;
          switch (command) {
            case 'interruption':
              focus.interrupt(begin: true);
            case 'noisy':
              focus.noisyEvents.add(null);
            case 'pause':
              stopping = wrapper.pause();
            case 'stop':
              stopping = wrapper.stop();
          }
          // No event-loop yield: native permission must already be gone even
          // though neither queued transport nor cleanup has completed.
          expect(native.prepared, isNull);
          expect(native.cancellations.length, cancellations + 1);
          expect(native.pauses, 0);
          expect(native.stops, 0);
          expect(focus.active, isTrue);
          native.releaseGates();
          await setting;
          if (stopping != null) await stopping;
          await _until(() => native.pauses + native.stops == 1);
          await _settle();
          if (command == 'interruption') {
            expect(focus.abandons, 0);
            focus.interrupt(begin: false);
            await _until(() => native.plays == 2);
            expect(focus.active, isTrue);
          } else {
            await _until(() => !focus.active);
            expect(native.plays, 1);
          }
        },
      );
    }

    for (final repeatOne in [false, true]) {
      test('identity commit retains focus and forwards incoming states '
          '(${repeatOne ? 'repeat one' : 'different track'})', () async {
        await wrapper.load(_fileSource('first'));
        await wrapper.play();
        final from = wrapper.currentOccurrence!;
        final plan = _plan(from, repeatOne ? 'first' : 'second');
        await wrapper.prepareNext(plan);
        await _settle();
        final events = <String>[];
        final states = <PlaybackState>[];
        final identities = <PlaybackTransition>[];
        final stateSubscription = wrapper.states.listen((state) {
          events.add('state');
          states.add(state);
        });
        final transitionSubscription = wrapper.transitions.listen((event) {
          events.add('identity');
          identities.add(event);
        });
        addTearDown(stateSubscription.cancel);
        addTearDown(transitionSubscription.cancel);

        final transition = native.commit();
        expect(events, ['identity']);
        expect(identities.single, same(transition));
        expect(wrapper.currentOccurrence, same(plan.toOccurrence));
        expect(identical(from.token, plan.toOccurrence.token), isFalse);
        await _settle();
        expect(events, ['identity', 'state']);
        expect(states.single.trackId, plan.toOccurrence.trackId);
        expect(states.single.position, const Duration(seconds: 2));
        expect(states.single.status, PlaybackStatus.playing);
        if (!repeatOne) {
          native.emit(
            PlaybackState(
              status: PlaybackStatus.completed,
              trackId: from.trackId,
            ),
          );
          await _settle();
          expect(states, hasLength(1));
        }
        expect(focus.requests, 1);
        expect(focus.abandons, 0);
        expect(focus.active, isTrue);
        expect(native.plays, 1);
      });
    }

    test(
      'repeat one drops queued outgoing timeline and terminal states',
      () async {
        native.tagOccurrences = true;
        await wrapper.load(_fileSource('first'));
        await wrapper.play();
        final from = wrapper.currentOccurrence!;
        final plan = _plan(from, 'first');
        await wrapper.prepareNext(plan);
        await _settle();
        final states = <PlaybackState>[];
        final subscription = wrapper.states.listen(states.add);
        addTearDown(subscription.cancel);

        // All three events already carry A's old occurrence, but their async
        // callbacks run after a synchronous A -> A identity commit.
        native.emit(
          native.state.copyWith(position: const Duration(seconds: 59)),
        );
        native.emit(native.state.copyWith(status: PlaybackStatus.playing));
        native.emit(native.state.copyWith(status: PlaybackStatus.completed));
        native.commit();
        await _settle();

        expect(states, hasLength(1));
        expect(states.single.occurrenceToken, same(plan.toOccurrence.token));
        expect(states.single.status, PlaybackStatus.playing);
        expect(states.single.position, const Duration(seconds: 2));
        expect(focus.requests, 1);
        expect(focus.abandons, 0);
        expect(focus.active, isTrue);
        // A stale completed callback must not clear the new playback intent.
        await wrapper.prepareNext(_plan(plan.toOccurrence, 'third'));
        expect(native.prepared?.toOccurrence.trackId, 'third');
      },
    );

    test(
      'repeat one rechecks identity when a forwarded state is delivered',
      () async {
        native.tagOccurrences = true;
        await wrapper.load(_fileSource('first'));
        await wrapper.play();
        final from = wrapper.currentOccurrence!;
        final plan = _plan(from, 'first');
        await wrapper.prepareNext(plan);
        await _settle();
        final states = <PlaybackState>[];
        final subscription = wrapper.states.listen(states.add);
        addTearDown(subscription.cancel);
        var committed = false;
        final rawSubscription = native.states.listen((state) {
          if (!committed && identical(state.occurrenceToken, from.token)) {
            // The focus listener has already queued this state for downstream
            // delivery. Its identity changes before that async delivery runs.
            committed = true;
            native.commit();
          }
        });
        addTearDown(rawSubscription.cancel);
        native.emit(
          native.state.copyWith(position: const Duration(seconds: 59)),
        );
        await _settle();

        expect(committed, isTrue);
        expect(states, hasLength(1));
        expect(states.single.position, const Duration(seconds: 2));
        expect(states.single.occurrenceToken, same(plan.toOccurrence.token));
        expect(focus.active, isTrue);
        expect(focus.abandons, 0);
      },
    );
  });

  group('SAF successor', () {
    const channel = MethodChannel(AndroidSafLibrary.channelName);
    late _NativeEngine native;
    late AndroidSafLibrary library;
    late SafPlaybackEngine wrapper;
    late int opened;
    late List<String> released;

    setUp(() {
      opened = 0;
      released = [];
      native = _NativeEngine();
      binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
        call,
      ) async {
        if (call.method == 'openPlayback') {
          opened++;
          return {
            'leaseId': 'lease-$opened',
            'uri': 'fd://${100 + opened}',
            'seekable': true,
          };
        }
        if (call.method == 'releasePlayback') {
          final id = (call.arguments as Map)['leaseId'] as String;
          released.add(id);
          native.calls.add('release:$id');
        }
        return null;
      });
      library = AndroidSafLibrary();
      wrapper = SafPlaybackEngine(engine: native, library: library);
    });

    tearDown(() async {
      native.releaseGates();
      await wrapper.dispose();
      await library.dispose();
      binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
    });

    test('SAF forwards crossfade controls and history without opening a descriptor', () async {
      await wrapper.load(_fileSource('first'));
      const settings = CrossfadeSettings(enabled: true);
      await wrapper.setCrossfadeSettings(settings);
      expect(wrapper.crossfadeSettings, same(settings));
      expect(wrapper.crossfadeCapability.available, isTrue);
      expect(wrapper.successorPreparationLeadTime, const Duration(seconds: 17));
      final event = OutgoingPlaybackEnded(
        occurrence: wrapper.currentOccurrence!,
        finalPosition: const Duration(seconds: 59),
        completed: true,
      );
      final received = <OutgoingPlaybackEnded>[];
      final subscription = wrapper.outgoingPlaybackEnded.listen(received.add);
      addTearDown(subscription.cancel);
      native.tailEvents.add(event);
      expect(received, [same(event)]);
      await wrapper.finishOutgoingPlayback();
      expect(native.calls, contains('finishTail'));
      expect(opened, 0);
      expect(released, isEmpty);
    });

    test(
      'late cancellation of a committed old token preserves a queued plan',
      () async {
        await wrapper.load(_fileSource('first'));
        final old = _plan(wrapper.currentOccurrence!, 'second');
        await wrapper.prepareNext(old);
        native.commit();
        final next = _plan(wrapper.currentOccurrence!, 'third');
        native.blockRate();
        final setting = wrapper.setPlaybackRate(1.25);
        await native.rateEntered!.future;
        final preparing = wrapper.prepareNext(next);
        final result = expectLater(
          preparing,
          completion(
            isA<PreparedSuccessor>().having(
              (value) => value.planToken,
              'plan token',
              same(next.planToken),
            ),
          ),
        );
        await wrapper.cancelPreparedNext(old.planToken);
        expect(native.preparations, [old]);
        native.releaseGates();
        await Future.wait([setting, result]);
        expect(native.preparations, [old, next]);
        expect(native.prepared, same(next));
      },
    );

    test(
      'targeted cancel rejects only its queued token and keeps another',
      () async {
        await wrapper.load(_fileSource('first'));
        final old = _plan(wrapper.currentOccurrence!, 'second');
        final next = _plan(wrapper.currentOccurrence!, 'third');
        native.blockRate();
        final setting = wrapper.setPlaybackRate(1.25);
        await native.rateEntered!.future;
        final cancelled = expectLater(
          wrapper.prepareNext(old),
          throwsStateError,
        );
        final kept = expectLater(wrapper.prepareNext(next), completes);
        await wrapper.cancelPreparedNext(old.planToken);
        native.releaseGates();
        await Future.wait([setting, cancelled, kept]);
        expect(native.preparations, [next]);
        expect(native.prepared, same(next));
      },
    );

    test(
      'content descriptors suppress preload until unloaded and released',
      () async {
        await wrapper.load(
          PlaybackSource(
            trackId: 'document',
            uri: Uri.parse('content://documents/tree/root/document/song'),
          ),
        );
        expect(native.loaded.single.uri.toString(), 'fd://101');
        expect(native.successorCapability.nativeAvailable, isTrue);
        expect(wrapper.successorCapability.nativeAvailable, isFalse);
        expect(
          wrapper.successorCapability.supportsSource(_fileSource('next')),
          isFalse,
        );
        await expectLater(
          wrapper.prepareNext(_plan(wrapper.currentOccurrence!, 'next')),
          throwsStateError,
        );
        expect(native.preparations, isEmpty);
        expect(opened, 1);
        expect(released, isEmpty);
        await wrapper.stop();
        expect(native.calls, ['stop', 'release:lease-1']);
        expect(wrapper.successorCapability.nativeAvailable, isTrue);
      },
    );

    test('file playback still rejects an incoming content source', () async {
      await wrapper.load(_fileSource('first'));
      final content = PlaybackSource(
        trackId: 'document',
        uri: Uri.parse('content://documents/tree/root/document/song'),
      );
      expect(wrapper.successorCapability.nativeAvailable, isTrue);
      await expectLater(
        wrapper.prepareNext(
          _plan(wrapper.currentOccurrence!, content.trackId, source: content),
        ),
        throwsStateError,
      );
      expect(native.preparations, isEmpty);
      expect(opened, 0);
    });
  });

  test(
    'external focus pause resumes with a fresh coordinator successor',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'successor-focus-',
      );
      final file = await File('${directory.path}/song.flac').writeAsBytes([0]);
      final native = _NativeEngine();
      final focus = _Focus();
      final wrapper = AudioFocusPlaybackEngine(engine: native, session: focus);
      final dependencies = AppDependencies.createInMemory(
        playbackEngine: wrapper,
      );
      try {
        final tracks = [
          for (final id in ['first', 'second'])
            MusicTrack(
              id: 'local:$id',
              sourceId: 'local',
              sourceType: MusicSourceType.local,
              title: id,
              filePath: file.path,
              duration: const Duration(seconds: 60),
            ),
        ];
        final coordinator = dependencies.playbackCoordinator;
        await coordinator.playQueue(tracks);
        await _until(() => coordinator.isPlaying);
        native.emit(
          native.state.copyWith(position: const Duration(seconds: 52)),
        );
        await _until(() => native.prepared != null);
        final original = native.prepared!;
        focus.interrupt(begin: true);
        expect(native.prepared, isNull);
        await _until(() => !coordinator.isPlaying);
        focus.interrupt(begin: false);
        await _until(() => native.preparations.length == 2);
        final replacement = native.preparations.last;
        expect(identical(original.planToken, replacement.planToken), isFalse);
        expect(replacement.fromOccurrence, same(original.fromOccurrence));
        expect(replacement.toOccurrence.trackId, tracks[1].id);
        expect(coordinator.currentTrack?.id, tracks[0].id);
        expect(coordinator.isPlaying, isTrue);
        expect(native.loaded, hasLength(1));
        expect(focus.abandons, 0);
      } finally {
        native.releaseGates();
        await dependencies.dispose();
        await focus.close();
        await directory.delete(recursive: true);
      }
    },
  );
}
