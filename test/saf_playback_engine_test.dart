import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/features/library/data/android_saf_library.dart';
import 'package:tuneberth/features/playback/data/saf_playback_engine.dart';
import 'package:tuneberth/features/playback/domain/playback_engine.dart';
import 'package:tuneberth/features/playback/domain/playback_source.dart';

const _channel = MethodChannel(AndroidSafLibrary.channelName);

PlaybackSource _source(String id) => PlaybackSource(
  trackId: id,
  uri: Uri.parse('content://test.documents/tree/root/document/$id'),
);

class _Engine implements PlaybackEngine {
  _Engine(this.calls);

  final List<String> calls;
  final controller = StreamController<PlaybackState>.broadcast(sync: true);
  final sources = <PlaybackSource>[];
  final positions = <Duration>[];
  final loadGates = <String, Completer<void>>{};
  final loadStarted = <String, Completer<void>>{};
  final loadErrors = <String, Object>{};
  Completer<void>? stopGate;
  Completer<void>? stopStarted;
  Completer<void>? disposeGate;
  Completer<void>? disposeStarted;
  Object? stopError;

  Future<void> waitForLoad(String id) =>
      loadStarted.putIfAbsent(id, Completer<void>.new).future;

  @override
  Stream<PlaybackState> get states => controller.stream;

  @override
  Future<void> load(
    PlaybackSource source, {
    Duration position = Duration.zero,
  }) async {
    sources.add(source);
    positions.add(position);
    calls.add('load:${source.trackId}:start');
    final started = loadStarted.putIfAbsent(
      source.trackId,
      Completer<void>.new,
    );
    if (!started.isCompleted) started.complete();
    await loadGates[source.trackId]?.future;
    final error = loadErrors[source.trackId];
    if (error != null) throw error;
    calls.add('load:${source.trackId}:done');
  }

  @override
  Future<void> stop() async {
    calls.add('stop:start');
    if (stopStarted?.isCompleted == false) stopStarted!.complete();
    await stopGate?.future;
    if (stopError != null) throw stopError!;
    calls.add('stop:done');
  }

  @override
  Future<void> dispose() async {
    calls.add('dispose:start');
    if (disposeStarted?.isCompleted == false) disposeStarted!.complete();
    await disposeGate?.future;
    calls.add('dispose:done');
    await controller.close();
  }

  @override
  Future<void> play() async => calls.add('play');
  @override
  Future<void> pause() async => calls.add('pause');
  @override
  Future<void> seek(Duration position) async =>
      calls.add('seek:${position.inMilliseconds}');
  @override
  Future<void> setVolume(double volume) async => calls.add('volume:$volume');
  @override
  Future<void> setMuted(bool muted) async => calls.add('muted:$muted');
  @override
  Future<void> setAudioDevice(String deviceId) async =>
      calls.add('device:$deviceId');
  @override
  Future<List<AudioOutputDeviceInfo>> listAudioDevices() async {
    calls.add('devices');
    return const [AudioOutputDeviceInfo(id: 'auto', label: 'Default')];
  }
}

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  late List<String> calls;
  late AndroidSafLibrary library;
  late SafPlaybackEngine wrapper;
  late _Engine engine;
  late Future<Object?> Function(String, Map<String, Object?>)? open;
  late Map<String, int> releaseFailures;
  var descriptor = 100;

  setUp(() {
    calls = [];
    open = null;
    releaseFailures = {};
    descriptor = 100;
    binding.defaultBinaryMessenger.setMockMethodCallHandler(_channel, (
      call,
    ) async {
      final arguments = call.arguments as Map;
      if (call.method == 'openPlayback') {
        final id = Uri.parse(arguments['documentUri'] as String)
            .pathSegments
            .last;
        calls.add('open:$id');
        final response = <String, Object?>{
          'leaseId': 'lease-$id',
          'uri': 'fd://${++descriptor}',
          'seekable': true,
        };
        return open == null ? response : open!(id, response);
      }
      if (call.method == 'releasePlayback') {
        final id = arguments['leaseId'] as String;
        calls.add('release:$id');
        final remaining = releaseFailures[id] ?? 0;
        if (remaining > 0) {
          releaseFailures[id] = remaining - 1;
          throw PlatformException(code: 'READ_FAILED', message: 'Close failed');
        }
      }
      return null;
    });
    library = AndroidSafLibrary();
    engine = _Engine(calls);
    wrapper = SafPlaybackEngine(engine: engine, library: library);
  });

  tearDown(() async {
    engine.stopError = null;
    releaseFailures.clear();
    for (final gate in engine.loadGates.values) {
      if (!gate.isCompleted) gate.complete();
    }
    if (engine.stopGate?.isCompleted == false) engine.stopGate!.complete();
    if (engine.disposeGate?.isCompleted == false) {
      engine.disposeGate!.complete();
    }
    await wrapper.dispose();
    await library.dispose();
    binding.defaultBinaryMessenger.setMockMethodCallHandler(_channel, null);
  });

  void before(String earlier, String later) {
    expect(calls, contains(earlier));
    expect(calls, contains(later));
    expect(
      calls.indexOf(earlier),
      lessThan(calls.indexOf(later)),
      reason: calls.join(', '),
    );
  }

  test(
    'content source gets a lease and retains headers, expiry and position',
    () async {
      final expiry = DateTime.utc(2027);
      final source = PlaybackSource(
        trackId: 'A',
        uri: _source('A').uri,
        headers: const {'User-Agent': 'Tuneberth'},
        expiresAt: expiry,
      );
      await wrapper.load(source, position: const Duration(seconds: 12));
      expect(engine.sources.single.uri.toString(), 'fd://101');
      expect(engine.sources.single.trackId, 'A');
      expect(engine.sources.single.headers, source.headers);
      expect(engine.sources.single.expiresAt, expiry);
      expect(engine.positions.single, const Duration(seconds: 12));
      expect(calls, isNot(contains('release:lease-A')));
    },
  );

  test(
    'replacement releases old FD only after the new load is complete',
    () async {
      await wrapper.load(_source('A'));
      engine.loadGates['B'] = Completer<void>();
      engine.loadGates['C'] = Completer<void>();
      final loadingB = wrapper.load(_source('B'));
      await engine.waitForLoad('B');
      final loadingC = wrapper.load(_source('C'));
      expect(calls, isNot(contains('release:lease-A')));
      engine.loadGates['B']!.complete();
      await engine.waitForLoad('C');
      expect(calls, contains('release:lease-A'));
      expect(calls, isNot(contains('release:lease-B')));
      engine.loadGates['C']!.complete();
      await Future.wait([loadingB, loadingC]);
      before('load:B:done', 'release:lease-A');
      before('release:lease-A', 'load:C:start');
      before('load:C:done', 'release:lease-B');
      expect(calls, isNot(contains('release:lease-C')));
    },
  );

  test('superseded pending open is released and intermediate queued load is skipped', () async {
    final started = Completer<void>();
    final pending = Completer<Object?>();
    Map<String, Object?>? acquired;
    open = (id, result) async {
      if (id != 'A') return result;
      acquired = result;
      started.complete();
      return pending.future;
    };
    final loadingA = wrapper.load(_source('A'));
    await started.future;
    final loadingB = wrapper.load(_source('B'));
    final loadingC = wrapper.load(_source('C'));
    pending.complete(acquired);
    await Future.wait([loadingA, loadingB, loadingC]);
    expect(engine.sources.map((source) => source.trackId), ['C']);
    expect(calls, isNot(contains('open:B')));
    before('release:lease-A', 'open:C');
  });

  test(
    'open failure leaves the old lease valid and queue accepts later loads',
    () async {
      await wrapper.load(_source('A'));
      open = (id, result) async {
        if (id == 'B') throw PlatformException(code: 'GRANT_DENIED');
        return result;
      };
      await expectLater(
        wrapper.load(_source('B')),
        throwsA(isA<AndroidSafException>()),
      );
      expect(calls, isNot(contains('stop:start')));
      expect(calls, isNot(contains('release:lease-A')));
      await wrapper.load(_source('C'));
      before('load:C:done', 'release:lease-A');
    },
  );

  test(
    'load failure unloads before releasing old and new descriptors',
    () async {
      await wrapper.load(_source('A'));
      final error = StateError('Cannot decode B');
      engine.loadErrors['B'] = error;
      await expectLater(wrapper.load(_source('B')), throwsA(same(error)));
      before('stop:done', 'release:lease-A');
      before('stop:done', 'release:lease-B');
      await wrapper.load(_source('C'));
      expect(engine.sources.last.trackId, 'C');
    },
  );

  test(
    'failed unload retains every possibly live lease until a successful stop',
    () async {
      await wrapper.load(_source('A'));
      final loadError = StateError('Load failed');
      engine.loadErrors['B'] = loadError;
      engine.stopError = StateError('Stop failed');
      await expectLater(wrapper.load(_source('B')), throwsA(same(loadError)));
      expect(calls.where((call) => call.startsWith('release:')), isEmpty);
      engine.stopError = null;
      await wrapper.stop();
      before('stop:done', 'release:lease-A');
      before('stop:done', 'release:lease-B');
    },
  );

  test(
    'old lease cleanup failure never stops successfully loaded new media',
    () async {
      await wrapper.load(_source('A'));
      releaseFailures['lease-A'] = 1;
      await expectLater(
        wrapper.load(_source('B')),
        throwsA(isA<AndroidSafException>()),
      );
      expect(calls, contains('load:B:done'));
      expect(calls, isNot(contains('stop:start')));
      expect(calls, isNot(contains('release:lease-B')));
      await wrapper.stop();
      expect(calls.where((call) => call == 'release:lease-A'), hasLength(2));
      before('stop:done', 'release:lease-B');
    },
  );

  test(
    'one release failure does not prevent cleanup of other unloaded leases',
    () async {
      await wrapper.load(_source('A'));
      engine.loadErrors['B'] = StateError('Decode failed');
      releaseFailures['lease-A'] = 1;
      await expectLater(wrapper.load(_source('B')), throwsStateError);
      expect(calls, contains('release:lease-B'));
      await wrapper.stop();
      expect(calls.where((call) => call == 'release:lease-A'), hasLength(2));
    },
  );

  test(
    'stop invalidates pending open and closes it without loading that FD',
    () async {
      await wrapper.load(_source('A'));
      final started = Completer<void>();
      final pending = Completer<Object?>();
      Map<String, Object?>? acquired;
      open = (_, result) async {
        acquired = result;
        started.complete();
        return pending.future;
      };
      final loading = wrapper.load(_source('B'));
      await started.future;
      final stopping = wrapper.stop();
      pending.complete(acquired);
      await Future.wait([loading, stopping]);
      expect(engine.sources.map((source) => source.trackId), ['A']);
      before('release:lease-B', 'stop:start');
      before('stop:done', 'release:lease-A');
    },
  );

  test(
    'stop during in-flight load waits for unload before releasing the new FD',
    () async {
      engine.loadGates['A'] = Completer<void>();
      engine.stopGate = Completer<void>();
      engine.stopStarted = Completer<void>();
      final loading = wrapper.load(_source('A'));
      await engine.waitForLoad('A');
      final stopping = wrapper.stop();
      expect(calls, isNot(contains('stop:start')));
      engine.loadGates['A']!.complete();
      await engine.stopStarted!.future;
      expect(calls, isNot(contains('release:lease-A')));
      engine.stopGate!.complete();
      await Future.wait([loading, stopping]);
      before('stop:done', 'release:lease-A');
    },
  );

  test('failed explicit stop keeps the lease until engine disposal confirms unload', () async {
    await wrapper.load(_source('A'));
    engine.stopError = StateError('Stop failed');
    await expectLater(wrapper.stop(), throwsStateError);
    expect(calls, isNot(contains('release:lease-A')));
    await wrapper.dispose();
    before('dispose:done', 'release:lease-A');
  });

  test(
    'dispose during pending open releases its late lease without loading it',
    () async {
      final started = Completer<void>();
      final pending = Completer<Object?>();
      Map<String, Object?>? acquired;
      open = (_, result) async {
        acquired = result;
        started.complete();
        return pending.future;
      };
      final loading = wrapper.load(_source('A'));
      await started.future;
      var closed = false;
      final closing = wrapper.dispose().then((_) => closed = true);
      await Future<void>.delayed(Duration.zero);
      expect(closed, isFalse);
      expect(calls, isNot(contains('dispose:start')));
      pending.complete(acquired);
      await Future.wait([loading, closing]);
      expect(engine.sources, isEmpty);
      before('release:lease-A', 'dispose:start');
    },
  );

  test('dispose during pending load keeps FD alive until engine disposal completes', () async {
    engine.loadGates['A'] = Completer<void>();
    engine.disposeGate = Completer<void>();
    engine.disposeStarted = Completer<void>();
    final loading = wrapper.load(_source('A'));
    await engine.waitForLoad('A');
    final closing = wrapper.dispose();
    engine.loadGates['A']!.complete();
    await engine.disposeStarted!.future;
    expect(calls, isNot(contains('release:lease-A')));
    engine.disposeGate!.complete();
    await Future.wait([loading, closing]);
    before('dispose:done', 'release:lease-A');
  });

  test('failed pending open cannot poison the disposal queue', () async {
    final started = Completer<void>();
    final pending = Completer<Object?>();
    open = (_, _) async {
      started.complete();
      return pending.future;
    };
    final loading = wrapper.load(_source('A'));
    final rejected = expectLater(loading, throwsA(isA<AndroidSafException>()));
    await started.future;
    final closing = wrapper.dispose();
    pending.completeError(PlatformException(code: 'SOURCE_UNAVAILABLE'));
    await rejected;
    await closing;
    expect(calls, contains('dispose:done'));
  });

  test(
    'superseded transport controls cannot play, pause or seek an older source',
    () async {
      engine.loadGates['A'] = Completer<void>();
      final loadingA = wrapper.load(_source('A'));
      await engine.waitForLoad('A');
      final playing = wrapper.play();
      final pausing = wrapper.pause();
      final seeking = wrapper.seek(const Duration(seconds: 2));
      final setting = wrapper.setVolume(0.4);
      final loadingB = wrapper.load(_source('B'));
      engine.loadGates['A']!.complete();
      await Future.wait([
        loadingA,
        playing,
        pausing,
        seeking,
        setting,
        loadingB,
      ]);
      expect(calls, isNot(contains('play')));
      expect(calls, isNot(contains('pause')));
      expect(calls, isNot(contains('seek:2000')));
      expect(calls, contains('volume:0.4'));
    },
  );

  test(
    'non-SAF sources are delegated intact and safely replace leased media',
    () async {
      await wrapper.load(_source('A'));
      final source = PlaybackSource(
        trackId: 'http',
        uri: Uri.parse('https://example.com/audio.mp3'),
        headers: const {'Range': 'bytes=0-'},
      );
      await wrapper.load(source);
      expect(identical(engine.sources.last, source), isTrue);
      expect(calls.where((call) => call.startsWith('open:')), ['open:A']);
      before('load:http:done', 'release:lease-A');
    },
  );

  test('states and engine capabilities are forwarded, with no calls after disposal', () async {
    final states = <PlaybackState>[];
    final subscription = wrapper.states.listen(states.add);
    const state = PlaybackState(status: PlaybackStatus.playing);
    engine.controller.add(state);
    expect(states, [state]);
    await wrapper.play();
    await wrapper.pause();
    await wrapper.seek(const Duration(seconds: 3));
    await wrapper.setVolume(0.6);
    await wrapper.setMuted(true);
    await wrapper.setAudioDevice('auto');
    expect((await wrapper.listAudioDevices()).single.id, 'auto');
    expect(
      calls,
      containsAll([
        'play',
        'pause',
        'seek:3000',
        'volume:0.6',
        'muted:true',
        'device:auto',
        'devices',
      ]),
    );
    await subscription.cancel();
    final closing = wrapper.dispose();
    expect(identical(closing, wrapper.dispose()), isTrue);
    await closing;
    final previous = calls.toList();
    await wrapper.load(_source('ignored'));
    await wrapper.play();
    await wrapper.pause();
    await wrapper.seek(Duration.zero);
    await wrapper.stop();
    await wrapper.setVolume(1);
    await wrapper.setMuted(false);
    await wrapper.setAudioDevice('ignored');
    expect(await wrapper.listAudioDevices(), isEmpty);
    expect(calls, previous);
  });
}
