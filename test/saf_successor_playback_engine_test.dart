import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/features/library/data/android_saf_library.dart';
import 'package:tuneberth/features/playback/data/saf_playback_engine.dart';
import 'package:tuneberth/features/playback/domain/playback_engine.dart';
import 'package:tuneberth/features/playback/domain/playback_source.dart';
import 'package:tuneberth/features/playback/domain/playback_transition.dart';

const _channel = MethodChannel(AndroidSafLibrary.channelName);

PlaybackSource _document(String id) => PlaybackSource(
  trackId: id,
  uri: Uri.parse('content://provider/tree/music/document/$id'),
);

PlaybackSource _file(String id) =>
    PlaybackSource(trackId: id, uri: Uri.file('/music/$id.wav'));

final class _Native
    implements
        PlaybackEngine,
        SuccessorPlaybackControl,
        NativeSourceLifetimeControl {
  final stateEvents = StreamController<PlaybackState>.broadcast(sync: true);
  final transitionEvents = StreamController<PlaybackTransition>.broadcast(
    sync: true,
  );
  final retirementEvents = StreamController<PlaybackOccurrence>.broadcast(
    sync: true,
  );
  final loaded = <PlaybackSource>[];
  final preparations = <SuccessorPlan>[];
  final cancellations = <Object?>[];
  final calls = <String>[];
  final prepareEntered = Completer<void>();
  PlaybackOccurrence? occurrence;
  SuccessorPlan? prepared;
  bool supportsDescriptors = true;
  bool gaplessVerified = false;
  bool failPrepare = false;
  bool failLoad = false;
  bool failDispose = false;
  bool retireDuringLoad = false;
  bool retireDuringPrepare = false;
  Completer<void>? loadGate;
  Completer<void>? prepareGate;
  Completer<void>? stopGate;
  Completer<void>? disposeGate;
  bool disposed = false;

  @override
  Stream<PlaybackState> get states => stateEvents.stream;
  @override
  Stream<PlaybackTransition> get transitions => transitionEvents.stream;
  @override
  Stream<PlaybackOccurrence> get retiredOccurrences => retirementEvents.stream;
  @override
  PlaybackOccurrence? get currentOccurrence => occurrence;
  @override
  SuccessorCapability get successorCapability => SuccessorCapability(
    nativeAvailable: true,
    gaplessVerified: gaplessVerified,
    supportsFileDescriptors: supportsDescriptors,
    supportsHttpSources: true,
  );

  @override
  Future<void> load(
    PlaybackSource source, {
    Duration position = Duration.zero,
  }) async {
    loaded.add(source);
    occurrence = PlaybackOccurrence(trackId: source.trackId);
    calls.add('load:${source.trackId}');
    if (retireDuringLoad) retire(occurrence!);
    await loadGate?.future;
    if (failLoad) throw StateError('open rejected');
  }

  @override
  Future<PreparedSuccessor> prepareNext(SuccessorPlan plan) async {
    preparations.add(plan);
    prepared = plan;
    if (!prepareEntered.isCompleted) prepareEntered.complete();
    if (retireDuringPrepare) retire(plan.toOccurrence);
    await prepareGate?.future;
    if (failPrepare) throw StateError('append rejected');
    return PreparedSuccessor(
      planToken: plan.planToken,
      level: SuccessorPreparationLevel.nativeQueued,
    );
  }

  @override
  Future<void> cancelPreparedNext([Object? planToken]) async {
    cancellations.add(planToken);
    if (planToken == null || identical(planToken, prepared?.planToken)) {
      prepared = null;
    }
    // Permission revocation deliberately does not imply source retirement.
  }

  PlaybackTransition commit() {
    final plan = prepared!;
    prepared = null;
    occurrence = plan.toOccurrence;
    final event = PlaybackTransition(
      planToken: plan.planToken,
      fromOccurrence: plan.fromOccurrence,
      toOccurrence: plan.toOccurrence,
      incomingPosition: Duration.zero,
      outgoingFinalPosition: const Duration(seconds: 30),
    );
    transitionEvents.add(event);
    return event;
  }

  void retire(PlaybackOccurrence source) => retirementEvents.add(source);

  @override
  Future<void> stop() async {
    calls.add('stop:start');
    await stopGate?.future;
    occurrence = null;
    prepared = null;
    calls.add('stop:done');
  }

  @override
  Future<void> dispose() async {
    if (disposed) return;
    calls.add('dispose:start');
    await disposeGate?.future;
    if (failDispose) throw StateError('native destruction failed');
    disposed = true;
    calls.add('dispose:done');
    await stateEvents.close();
    await transitionEvents.close();
    await retirementEvents.close();
  }

  void releaseGates() {
    for (final gate in [loadGate, prepareGate, stopGate, disposeGate]) {
      if (gate != null && !gate.isCompleted) gate.complete();
    }
  }

  @override
  Future<void> play() async => calls.add('play');
  @override
  Future<void> pause() async => calls.add('pause');
  @override
  Future<void> seek(Duration position) async => calls.add('seek');
  @override
  Future<void> setVolume(double volume) async {}
  @override
  Future<void> setMuted(bool muted) async {}
  @override
  Future<void> setAudioDevice(String deviceId) async {}
  @override
  Future<List<AudioOutputDeviceInfo>> listAudioDevices() async => const [];
}

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  late _Native native;
  late AndroidSafLibrary library;
  late SafPlaybackEngine wrapper;
  late List<String> opened;
  late List<String> released;
  late Map<String, int> releaseFailures;
  late Set<String> pipes;
  Future<Object?> Function(String, Map<String, Object?>)? open;
  var sequence = 0;

  Future<void> until(bool Function() predicate) async {
    for (var attempt = 0; attempt < 300 && !predicate(); attempt++) {
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
    expect(predicate(), isTrue, reason: 'SAF operation did not complete');
  }

  Future<void> settle() => Future<void>.delayed(Duration.zero);

  SuccessorPlan plan(String id, {PlaybackSource? source}) => SuccessorPlan(
    planToken: Object(),
    fromOccurrence: wrapper.currentOccurrence!,
    toOccurrence: PlaybackOccurrence(trackId: id),
    source: source ?? _document(id),
  );

  setUp(() {
    native = _Native();
    opened = [];
    released = [];
    releaseFailures = {};
    pipes = {};
    sequence = 0;
    open = null;
    binding.defaultBinaryMessenger.setMockMethodCallHandler(_channel, (
      call,
    ) async {
      final args = call.arguments as Map;
      if (call.method == 'openPlayback') {
        final id = Uri.parse(args['documentUri'] as String).pathSegments.last;
        opened.add(id);
        final number = ++sequence;
        final result = <String, Object?>{
          'leaseId': '$id-$number',
          'uri': 'fd://${100 + number}',
          'seekable': !pipes.contains(id),
        };
        return open == null ? result : open!(id, result);
      }
      if (call.method == 'releasePlayback') {
        final id = args['leaseId'] as String;
        released.add(id);
        final failures = releaseFailures[id] ?? 0;
        if (failures > 0) {
          releaseFailures[id] = failures - 1;
          throw PlatformException(code: 'READ_FAILED');
        }
      }
      return null;
    });
    library = AndroidSafLibrary();
    wrapper = SafPlaybackEngine(engine: native, library: library);
  });

  tearDown(() async {
    native.releaseGates();
    native.failDispose = false;
    releaseFailures.clear();
    await wrapper.dispose();
    await library.dispose();
    binding.defaultBinaryMessenger.setMockMethodCallHandler(_channel, null);
  });

  test(
    'file to document preserves plan identities and bound descriptor',
    () async {
      await wrapper.load(_file('A'));
      final candidate = plan('B');
      expect(wrapper.successorCapability.supportsContentUris, isTrue);
      expect(wrapper.successorCapability.supportsHttpSources, isTrue);
      expect(
        wrapper.successorCapability.supportsSource(candidate.source),
        isTrue,
      );
      final result = await wrapper.prepareNext(candidate);
      final forwarded = native.preparations.single;
      expect(result.planToken, same(candidate.planToken));
      expect(result.level, SuccessorPreparationLevel.nativeQueued);
      expect(forwarded.planToken, same(candidate.planToken));
      expect(forwarded.fromOccurrence, same(candidate.fromOccurrence));
      expect(forwarded.toOccurrence, same(candidate.toOccurrence));
      expect(forwarded.source.uri.toString(), 'fd://101');
      expect(forwarded.source.trackId, 'B');
      expect(released, isEmpty);
      final received = <PlaybackTransition>[];
      final subscription = wrapper.transitions.listen(received.add);
      final transition = native.commit();
      expect(received.single, same(transition));
      expect(wrapper.currentOccurrence, same(candidate.toOccurrence));
      await settle();
      expect(released, isEmpty);
      await subscription.cancel();
    },
  );

  test(
    'transition never releases outgoing FD without native retirement',
    () async {
      await wrapper.load(_document('A'));
      final outgoing = wrapper.currentOccurrence!;
      final candidate = plan('B');
      await wrapper.prepareNext(candidate);
      native.commit();
      await settle();
      expect(opened, ['A', 'B']);
      expect(released, isEmpty);
      native.retire(outgoing);
      await until(() => released.contains('A-1'));
      expect(released, ['A-1']);
      expect(native.calls, isNot(contains('stop:start')));
      expect(wrapper.currentOccurrence, same(candidate.toOccurrence));
    },
  );

  test('same document repeated uses separate occurrence leases', () async {
    await wrapper.load(_document('A'));
    final outgoing = wrapper.currentOccurrence!;
    final candidate = plan('A');
    await wrapper.prepareNext(candidate);
    expect(native.loaded.single.uri.toString(), 'fd://101');
    expect(native.preparations.single.source.uri.toString(), 'fd://102');
    native.commit();
    native.retire(outgoing);
    await until(() => released.isNotEmpty);
    expect(released, ['A-1']);
    expect(wrapper.currentOccurrence, same(candidate.toOccurrence));
    await wrapper.stop();
    expect(released, ['A-1']);
    native.retire(candidate.toOccurrence);
    await until(() => released.contains('A-2'));
    expect(released, ['A-1', 'A-2']);
  });

  test(
    'nonseekable candidate is returned without entering native playback',
    () async {
      pipes.add('B');
      await wrapper.load(_document('A'));
      await expectLater(wrapper.prepareNext(plan('B')), throwsUnsupportedError);
      expect(native.preparations, isEmpty);
      expect(released, ['B-2']);
      expect(native.calls, isNot(contains('stop:start')));
      expect(wrapper.successorCapability.nativeAvailable, isTrue);
    },
  );

  test(
    'nonseekable current document retains ordinary playback fallback',
    () async {
      pipes.add('A');
      await wrapper.load(_document('A'));
      expect(wrapper.successorCapability.nativeAvailable, isFalse);
      await expectLater(wrapper.prepareNext(plan('B')), throwsStateError);
      expect(opened, ['A']);
      expect(released, isEmpty);
      await wrapper.play();
      expect(native.calls.last, 'play');
    },
  );

  test(
    'unverified descriptor capability rejects content before opening',
    () async {
      native.supportsDescriptors = false;
      await wrapper.load(_file('A'));
      expect(wrapper.successorCapability.supportsContentUris, isFalse);
      await expectLater(wrapper.prepareNext(plan('B')), throwsStateError);
      expect(opened, isEmpty);
      expect(native.preparations, isEmpty);
    },
  );

  test(
    'cancel during provider open returns late FD without native handoff',
    () async {
      await wrapper.load(_document('A'));
      final entered = Completer<void>();
      final gate = Completer<Object?>();
      Map<String, Object?>? response;
      open = (id, result) {
        response = result;
        entered.complete();
        return gate.future;
      };
      final candidate = plan('B');
      final rejected = expectLater(
        wrapper.prepareNext(candidate),
        throwsStateError,
      );
      await entered.future;
      await wrapper.cancelPreparedNext(candidate.planToken);
      expect(released, isEmpty);
      gate.complete(response);
      await rejected;
      expect(native.preparations, isEmpty);
      expect(released, ['B-2']);
    },
  );

  test(
    'source replacement invalidates pending open before native handoff',
    () async {
      await wrapper.load(_document('A'));
      final outgoing = wrapper.currentOccurrence!;
      final entered = Completer<void>();
      final gate = Completer<Object?>();
      Map<String, Object?>? response;
      open = (id, result) {
        response = result;
        entered.complete();
        return gate.future;
      };
      final rejected = expectLater(
        wrapper.prepareNext(plan('B')),
        throwsStateError,
      );
      await entered.future;
      final replacement = wrapper.load(_file('C'));
      gate.complete(response);
      await Future.wait([rejected, replacement]);
      expect(native.preparations, isEmpty);
      expect(native.loaded.map((source) => source.trackId), ['A', 'C']);
      expect(released, ['B-2']);
      native.retire(outgoing);
      await until(() => released.contains('A-1'));
      expect(released, ['B-2', 'A-1']);
    },
  );

  test(
    'native cancellation completion alone does not close a borrowed FD',
    () async {
      await wrapper.load(_document('A'));
      final candidate = plan('B');
      await wrapper.prepareNext(candidate);
      await wrapper.cancelPreparedNext(candidate.planToken);
      await settle();
      expect(native.prepared, isNull);
      expect(released, isEmpty);
      expect(wrapper.successorCapability.nativeAvailable, isFalse);
      await expectLater(wrapper.prepareNext(plan('C')), throwsStateError);
      expect(opened, ['A', 'B']);
      native.retire(candidate.toOccurrence);
      await until(() => released.contains('B-2'));
      expect(released, ['B-2']);
      expect(wrapper.currentOccurrence, same(candidate.fromOccurrence));
      expect(wrapper.successorCapability.nativeAvailable, isTrue);
    },
  );

  test(
    'failed native prepare retains FD after stop until retirement',
    () async {
      await wrapper.load(_document('A'));
      final outgoing = wrapper.currentOccurrence!;
      native.failPrepare = true;
      final candidate = plan('B');
      await expectLater(wrapper.prepareNext(candidate), throwsStateError);
      expect(native.cancellations, contains(same(candidate.planToken)));
      expect(released, isEmpty);
      expect(wrapper.successorCapability.nativeAvailable, isFalse);
      await wrapper.stop();
      expect(released, isEmpty);
      expect(wrapper.successorCapability.nativeAvailable, isFalse);
      native.retire(outgoing);
      native.retire(candidate.toOccurrence);
      await until(() => released.length == 2);
      expect(released, ['A-1', 'B-2']);
      expect(wrapper.successorCapability.nativeAvailable, isTrue);
    },
  );

  test(
    'retirement during pending append waits for serial ownership to settle',
    () async {
      await wrapper.load(_document('A'));
      native.prepareGate = Completer<void>();
      native.failPrepare = true;
      final candidate = plan('B');
      final rejected = expectLater(
        wrapper.prepareNext(candidate),
        throwsStateError,
      );
      await native.prepareEntered.future;
      native.retire(candidate.toOccurrence);
      expect(released, isEmpty);
      native.prepareGate!.complete();
      await rejected;
      await until(() => released.contains('B-2'));
      expect(wrapper.successorCapability.nativeAvailable, isTrue);
    },
  );

  test(
    'targeted cancellation of an old plan preserves the newer candidate',
    () async {
      await wrapper.load(_document('A'));
      final outgoing = wrapper.currentOccurrence!;
      final old = plan('B');
      await wrapper.prepareNext(old);
      native.commit();
      final next = plan('C');
      await wrapper.prepareNext(next);
      await wrapper.cancelPreparedNext(old.planToken);
      expect(native.prepared?.planToken, same(next.planToken));
      expect(released, isEmpty);
      native.retire(outgoing);
      await until(() => released.contains('A-1'));
      expect(released, ['A-1']);
    },
  );

  test('retired FD close failure never stops its playing successor', () async {
    await wrapper.load(_document('A'));
    final outgoing = wrapper.currentOccurrence!;
    final candidate = plan('B');
    await wrapper.prepareNext(candidate);
    native.commit();
    releaseFailures['A-1'] = 1;
    native.retire(outgoing);
    await until(() => released.contains('A-1'));
    await settle();
    expect(native.calls, isNot(contains('stop:start')));
    expect(released, ['A-1']);
    expect(wrapper.successorCapability.nativeAvailable, isFalse);
    await wrapper.stop();
    expect(released, ['A-1', 'A-1']);
    native.retire(candidate.toOccurrence);
    await until(() => released.contains('B-2'));
    expect(released, ['A-1', 'A-1', 'B-2']);
    expect(wrapper.successorCapability.nativeAvailable, isTrue);
  });

  test(
    'successful stop command still waits for each native reader to retire',
    () async {
      await wrapper.load(_document('A'));
      final outgoing = wrapper.currentOccurrence!;
      final candidate = plan('B');
      await wrapper.prepareNext(candidate);
      native.stopGate = Completer<void>();
      final stopping = wrapper.stop();
      await until(() => native.calls.contains('stop:start'));
      expect(released, isEmpty);
      native.stopGate!.complete();
      await stopping;
      expect(native.calls.last, 'stop:done');
      expect(released, isEmpty);
      native.retire(outgoing);
      await until(() => released.contains('A-1'));
      expect(released, ['A-1']);
      native.retire(candidate.toOccurrence);
      await until(() => released.contains('B-2'));
      expect(released, ['A-1', 'B-2']);
    },
  );

  test('prepared content candidate does not inherit file-only gapless verification', () async {
    native.gaplessVerified = true;
    await wrapper.load(_file('A'));
    expect(wrapper.successorCapability.gaplessVerified, isTrue);
    final candidate = plan('B');
    await wrapper.prepareNext(candidate);
    expect(wrapper.successorCapability.gaplessVerified, isFalse);
    await wrapper.cancelPreparedNext(candidate.planToken);
    expect(wrapper.successorCapability.gaplessVerified, isFalse);
    native.retire(candidate.toOccurrence);
    await until(() => released.contains('B-1'));
    expect(wrapper.successorCapability.gaplessVerified, isTrue);
  });

  test(
    'queued plans cannot replace ownership of the same candidate occurrence',
    () async {
      await wrapper.load(_document('A'));
      final entered = Completer<void>();
      final gate = Completer<Object?>();
      Map<String, Object?>? response;
      open = (id, result) {
        response = result;
        entered.complete();
        return gate.future;
      };
      final candidate = plan('B');
      final preparing = wrapper.prepareNext(candidate);
      await entered.future;
      final duplicate = SuccessorPlan(
        planToken: Object(),
        fromOccurrence: candidate.fromOccurrence,
        toOccurrence: candidate.toOccurrence,
        source: candidate.source,
      );
      final rejected = expectLater(
        wrapper.prepareNext(duplicate),
        throwsStateError,
      );
      gate.complete(response);
      await Future.wait([preparing, rejected]);
      expect(opened, ['A', 'B']);
      expect(native.preparations, hasLength(1));
      native.retire(candidate.toOccurrence);
      await until(() => released.contains('B-2'));
      expect(released, ['B-2']);
    },
  );

  test(
    'replacement completion retains the previous reader until retirement',
    () async {
      await wrapper.load(_document('A'));
      final outgoing = wrapper.currentOccurrence!;
      await wrapper.load(_document('B'));
      expect(native.loaded.map((source) => source.trackId), ['A', 'B']);
      expect(released, isEmpty);
      expect(wrapper.successorCapability.nativeAvailable, isFalse);
      native.retire(outgoing);
      await until(() => released.contains('A-1'));
      expect(released, ['A-1']);
      expect(wrapper.currentOccurrence?.trackId, 'B');
      expect(wrapper.successorCapability.nativeAvailable, isTrue);
    },
  );

  test('primary retirement during a pending load is retained until ownership settles', () async {
    native.loadGate = Completer<void>();
    final loading = wrapper.load(_document('A'));
    await until(() => native.loaded.isNotEmpty);
    native.retire(native.currentOccurrence!);
    expect(released, isEmpty);
    native.loadGate!.complete();
    await loading;
    await until(() => released.contains('A-1'));
    expect(released, ['A-1']);
  });

  test(
    'synchronous primary retirement before load returns is not lost',
    () async {
      native.retireDuringLoad = true;
      await wrapper.load(_document('A'));
      await until(() => released.contains('A-1'));
      expect(released, ['A-1']);
    },
  );

  test('failed primary load and stop retain every unretired reader', () async {
    await wrapper.load(_document('A'));
    final outgoing = wrapper.currentOccurrence!;
    native.failLoad = true;
    native.loadGate = Completer<void>();
    final rejected = expectLater(
      wrapper.load(_document('B')),
      throwsStateError,
    );
    await until(() => native.loaded.length == 2);
    final incoming = native.currentOccurrence!;
    native.loadGate!.complete();
    await rejected;
    expect(native.calls, contains('stop:done'));
    expect(released, isEmpty);
    native.retire(incoming);
    await until(() => released.contains('B-2'));
    expect(released, ['B-2']);
    native.retire(outgoing);
    await until(() => released.contains('A-1'));
    expect(released, ['B-2', 'A-1']);
  });

  test(
    'candidate retirement before prepare ACK never loses its lease',
    () async {
      await wrapper.load(_document('A'));
      native.retireDuringPrepare = true;
      final candidate = plan('B');
      await wrapper.prepareNext(candidate);
      await until(() => released.contains('B-2'));
      expect(released, ['B-2']);
      expect(wrapper.currentOccurrence, same(candidate.fromOccurrence));
    },
  );

  test(
    'retired close retries do not fail a successfully loaded replacement',
    () async {
      await wrapper.load(_document('A'));
      final outgoing = wrapper.currentOccurrence!;
      await wrapper.load(_document('B'));
      releaseFailures['A-1'] = 2;
      native.retire(outgoing);
      await until(() => released.contains('A-1'));
      await settle();
      await wrapper.load(_document('C'));
      expect(wrapper.currentOccurrence?.trackId, 'C');
      expect(native.calls, isNot(contains('stop:start')));
      expect(released, ['A-1', 'A-1']);
      await wrapper.stop();
      expect(released, ['A-1', 'A-1', 'A-1']);
    },
  );

  test(
    'native disposal failure retains all descriptors until confirmed',
    () async {
      await wrapper.load(_document('A'));
      native.failDispose = true;
      await expectLater(wrapper.dispose(), throwsStateError);
      expect(released, isEmpty);
      native.failDispose = false;
      await wrapper.dispose();
      expect(released, ['A-1']);
    },
  );

  test('descriptor close after native disposal can be retried', () async {
    await wrapper.load(_document('A'));
    releaseFailures['A-1'] = 1;
    await expectLater(wrapper.dispose(), throwsA(isA<AndroidSafException>()));
    expect(native.disposed, isTrue);
    expect(released, ['A-1']);
    await wrapper.dispose();
    expect(released, ['A-1', 'A-1']);
    expect(native.calls.where((call) => call == 'dispose:start'), hasLength(1));
  });

  test(
    'disposal holds all borrowed FDs until native disposal confirms',
    () async {
      await wrapper.load(_document('A'));
      await wrapper.prepareNext(plan('B'));
      native.disposeGate = Completer<void>();
      final closing = wrapper.dispose();
      await until(() => native.calls.contains('dispose:start'));
      expect(released, isEmpty);
      native.disposeGate!.complete();
      await closing;
      expect(released, ['A-1', 'B-2']);
      expect(native.cancellations.last, isNull);
    },
  );
}
