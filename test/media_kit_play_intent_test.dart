import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart';
import 'package:tuneberth/features/playback/data/media_kit_playback_engine.dart';
import 'package:tuneberth/features/playback/data/mpv_replay_gain_backend.dart';
import 'package:tuneberth/features/playback/domain/playback_source.dart';
import 'package:tuneberth/features/playback/domain/replay_gain_settings.dart';

// Exercises the production engine through the actual Player forwarding layer,
// without loading libmpv or needing an audio output device.
class _NativeHost implements NativePlayer {
  final properties = <String, String>{
    'audio-pitch-correction': 'yes',
    'speed': '1',
    'options/replaygain': 'no',
    'options/replaygain-preamp': '0',
    'options/replaygain-fallback': '0',
    'options/replaygain-clip': 'no',
  };
  final calls = <String>[];
  Future<void> Function(String property, String value)? beforeWrite;
  Future<void> Function()? beforeOpen;
  bool failRate = false;
  bool unknownSpeed = false;

  @override
  PlayerConfiguration get configuration => const PlayerConfiguration();

  @override
  PlayerStream get stream => _EmptyStreams();

  @override
  Future<void> setProperty(
    String property,
    String value, {
    bool waitForInitialization = true,
  }) async {
    await beforeWrite?.call(property, value);
    properties[property] = value;
  }

  @override
  Future<String> getProperty(
    String property, {
    bool waitForInitialization = true,
  }) async => property == 'speed' && unknownSpeed
      ? 'unconfirmed'
      : properties[property]!;

  @override
  Future<void> setRate(double rate, {bool synchronized = true}) async {
    if (failRate) throw StateError('rate rejected');
    properties['speed'] = '$rate';
  }

  @override
  Future<void> open(
    Playable playable, {
    bool play = true,
    bool synchronized = true,
  }) async {
    calls.add('open');
    await beforeOpen?.call();
  }

  @override
  Future<void> play({bool synchronized = true}) async => calls.add('play');

  @override
  Future<void> pause({bool synchronized = true}) async => calls.add('pause');

  @override
  Future<void> stop({
    bool synchronized = true,
    bool open = false,
    bool notify = true,
  }) async => calls.add('stop');

  @override
  Future<void> setVolume(double volume, {bool synchronized = true}) async =>
      calls.add('volume');

  @override
  Future<void> dispose({bool synchronized = true}) async =>
      calls.add('dispose');

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _EmptyStreams implements PlayerStream {
  @override
  Stream<bool> get playing => const Stream.empty();
  @override
  Stream<bool> get buffering => const Stream.empty();
  @override
  Stream<bool> get completed => const Stream.empty();
  @override
  Stream<Duration> get position => const Stream.empty();
  @override
  Stream<Duration> get duration => const Stream.empty();
  @override
  Stream<String> get error => const Stream.empty();
  @override
  Stream<PlayerLog> get log => const Stream.empty();
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Completer<void> _releaseOnTearDown() {
  final gate = Completer<void>();
  addTearDown(() {
    if (!gate.isCompleted) gate.complete();
  });
  return gate;
}

PlaybackSource _source(String id) =>
    PlaybackSource(trackId: id, uri: Uri.parse('https://example.test/$id.mp3'));

void main() {
  late _NativeHost native;
  late MediaKitPlaybackEngine engine;

  setUp(() {
    native = _NativeHost();
    engine = MediaKitPlaybackEngine(player: Player(platformPlayer: native));
    addTearDown(engine.dispose);
  });

  Future<({Completer<void> release, Future<void> held})> holdGainGate() async {
    final entered = Completer<void>();
    final release = _releaseOnTearDown();
    final backend = engine.replayGainBackend as MpvReplayGainBackend;
    final held = backend.runWhenConfirmed(() async {
      entered.complete();
      await release.future;
    });
    await entered.future;
    return (release: release, held: held);
  }

  Future<({Completer<void> release, Future<void> entered})>
  holdRatePreparation() async {
    native.failRate = true;
    native.unknownSpeed = true;
    await expectLater(engine.setPlaybackRate(1.5), throwsStateError);
    native.failRate = false;
    native.unknownSpeed = false;
    native.calls.clear();
    final entered = Completer<void>();
    final release = _releaseOnTearDown();
    native.beforeWrite = (property, value) async {
      if (property == 'audio-pitch-correction') {
        if (!entered.isCompleted) entered.complete();
        await release.future;
      }
    };
    return (release: release, entered: entered.future);
  }

  for (final interrupt in ['pause', 'stop', 'load', 'dispose']) {
    test('$interrupt cancels play queued behind gain transaction', () async {
      final gate = await holdGainGate();
      final pending = engine.play();
      Future<void>? disposal;
      switch (interrupt) {
        case 'pause':
          await engine.pause();
        case 'stop':
          await engine.stop();
        case 'load':
          await engine.load(_source('new'));
        case 'dispose':
          disposal = engine.dispose();
      }
      gate.release.complete();
      await gate.held;
      await pending;
      await disposal;
      expect(native.calls.where((call) => call == 'play'), isEmpty);
    });
  }

  test(
    'only newest play waiting behind gain transaction starts audio',
    () async {
      final gate = await holdGainGate();
      final older = engine.play();
      final newer = engine.play();
      gate.release.complete();
      await Future.wait([gate.held, older, newer]);
      expect(native.calls.where((call) => call == 'play'), hasLength(1));
    },
  );

  test('new source play survives invalidated old play', () async {
    final gate = await holdGainGate();
    final older = engine.play();
    await engine.load(_source('new'));
    final newer = engine.play();
    gate.release.complete();
    await Future.wait([gate.held, older, newer]);
    expect(native.calls.where((call) => call == 'play'), hasLength(1));
  });

  test('cancelled play ignores a queued gain confirmation failure', () async {
    final gate = await holdGainGate();
    final backend = engine.replayGainBackend as MpvReplayGainBackend;
    native.properties['options/replaygain'] = 'unconfirmed';
    final rejectedApply = expectLater(
      backend.apply(ReplayGainSettings(mode: ReplayGainMode.track)),
      throwsA(isA<ReplayGainStateUnknownException>()),
    );
    final states = <Object>[];
    final subscription = engine.states.listen(states.add);
    addTearDown(subscription.cancel);
    final pending = engine.play();
    await engine.pause();
    gate.release.complete();
    await Future.wait([gate.held, rejectedApply, pending]);
    expect(native.calls.where((call) => call == 'play'), isEmpty);
    expect(states, isEmpty);
  });

  for (final interrupt in ['pause', 'stop', 'load', 'dispose']) {
    test('$interrupt cancels play waiting for rate confirmation', () async {
      final gate = await holdRatePreparation();
      final pending = engine.play();
      await gate.entered;
      Future<void>? interrupting;
      switch (interrupt) {
        case 'pause':
          await engine.pause();
        case 'stop':
          await engine.stop();
        case 'load':
          interrupting = engine.load(_source('new'));
        case 'dispose':
          interrupting = engine.dispose();
      }
      gate.release.complete();
      await pending;
      await interrupting;
      expect(native.calls.where((call) => call == 'play'), isEmpty);
    });
  }

  test('newest play survives an older rate preparation', () async {
    final gate = await holdRatePreparation();
    final older = engine.play();
    await gate.entered;
    await engine.pause();
    final newer = engine.play();
    gate.release.complete();
    await Future.wait([older, newer]);
    expect(native.calls.where((call) => call == 'play'), hasLength(1));
  });

  test('cancelled play ignores a late rate confirmation failure', () async {
    final gate = await holdRatePreparation();
    final pending = engine.play();
    await gate.entered;
    await engine.pause();
    native.failRate = true;
    gate.release.complete();
    await pending;
    expect(native.calls.where((call) => call == 'play'), isEmpty);
  });

  test('pause during load preserves the source preparation', () async {
    final opened = Completer<void>();
    final release = _releaseOnTearDown();
    native.beforeOpen = () async {
      opened.complete();
      await release.future;
    };
    final loading = engine.load(_source('new'));
    await opened.future;
    await engine.pause();
    release.complete();
    await loading;
    expect(native.calls.where((call) => call == 'volume'), hasLength(1));
    expect(native.calls.where((call) => call == 'play'), isEmpty);
    await engine.play();
    expect(native.calls.where((call) => call == 'play'), hasLength(1));
  });
}
