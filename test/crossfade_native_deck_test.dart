import 'dart:async';
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart';
import 'package:tuneberth/features/playback/data/media_kit_playback_engine.dart';
import 'package:tuneberth/features/playback/data/mpv_successor_event_client.dart';
import 'package:tuneberth/features/playback/domain/crossfade_control.dart';
import 'package:tuneberth/features/playback/domain/equalizer_settings.dart';
import 'package:tuneberth/features/playback/domain/playback_engine.dart';
import 'package:tuneberth/features/playback/domain/playback_source.dart';
import 'package:tuneberth/features/playback/domain/playback_transition.dart';

// The real Player forwards to this fake native host. Tests exercise production
// deck identity and gain ownership without claiming actual mixed audio output.
final class _Host implements NativePlayer {
  final properties = <String, String>{
    'audio-pitch-correction': 'yes',
    'speed': '1',
    'volume': '70',
    'af': '',
    'audio-device': 'auto',
  };
  final volumes = <double>[];
  final calls = <String>[];
  Future<void> Function()? beforeOpen;
  Future<void> Function(double)? beforeVolume;
  String? forcedVolumeReadback;
  bool failVolume = false;

  @override
  PlayerConfiguration get configuration => const PlayerConfiguration();
  @override
  PlayerStream get stream => _Streams();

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
  Future<void> setVolume(double volume, {bool synchronized = true}) async {
    calls.add('volume');
    await beforeVolume?.call(volume);
    if (failVolume) throw StateError('native volume rejected');
    properties['volume'] = '$volume';
    volumes.add(volume);
  }

  @override
  Future<String> getProperty(
    String property, {
    bool waitForInitialization = true,
  }) async => property == 'volume' && forcedVolumeReadback != null
      ? forcedVolumeReadback!
      : properties[property]!;

  @override
  Future<void> setProperty(
    String property,
    String value, {
    bool waitForInitialization = true,
  }) async => properties[property] = value;

  @override
  Future<void> setRate(double rate, {bool synchronized = true}) async =>
      properties['speed'] = '$rate';
  @override
  Future<void> command(
    List<String> command, {
    bool waitForInitialization = true,
  }) async {
    if (command.take(2).join(' ') == 'af add') {
      properties['af'] = [
        if (properties['af']!.isNotEmpty) properties['af']!,
        command.last,
      ].join(',');
    } else if (command.take(2).join(' ') == 'af remove') {
      final prefix = '${command.last}:';
      properties['af'] = properties['af']!
          .split(',')
          .where((value) => !value.startsWith(prefix))
          .join(',');
    }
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
  Future<void> dispose({bool synchronized = true}) async =>
      calls.add('dispose');
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _Streams implements PlayerStream {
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

final class _Client
    implements NativeSuccessorEventClient, NativePrefetchControl {
  final controller = StreamController<NativePlaybackEvent>.broadcast();
  bool closed = false;
  @override
  Stream<NativePlaybackEvent> get events => controller.stream;
  @override
  int? get playingEntryId => null;
  @override
  List<int> readPlaylistEntryIds() => [];
  @override
  void drain() {}
  @override
  void setPaused(bool paused) {}
  @override
  void continueLoad(int hookId, {required bool allowed}) {}
  @override
  void setPrefetchEnabled(bool enabled) {}
  @override
  Future<void> close() async {
    closed = true;
    await controller.close();
  }
}

PlaybackSource _source(String id) =>
    PlaybackSource(trackId: id, uri: Uri.parse('https://source.test/$id.wav'));

Completer<void> _gate() {
  final gate = Completer<void>();
  addTearDown(() {
    if (!gate.isCompleted) gate.complete();
  });
  return gate;
}

void main() {
  late _Host host;
  late MediaKitPlaybackEngine engine;

  setUp(() {
    host = _Host();
    engine = MediaKitPlaybackEngine(player: Player(platformPlayer: host));
    addTearDown(engine.dispose);
  });

  test('implements the internal deck contract', () {
    expect(engine, isA<CrossfadeDeck>());
    expect(engine.lastPlaybackState.status, PlaybackStatus.idle);
  });

  test(
    'capability initialization alone never claims active or decoded audio',
    () async {
      await engine.dispose();
      final client = _Client();
      engine = MediaKitPlaybackEngine(
        player: Player(platformPlayer: host),
        successorClient: client,
      );
      await Future.wait([
        engine.initializeNativeCapabilities(),
        engine.initializeNativeCapabilities(),
      ]);
      expect(engine.currentOccurrence, isNull);
      expect(engine.lastPlaybackState.status, PlaybackStatus.idle);
      expect(engine.successorCapability.nativeAvailable, isFalse);
      expect(engine.successorCapability.supportsFileDescriptors, isTrue);
      expect(host.calls.where((call) => call == 'open'), isEmpty);
      await engine.dispose();
      expect(client.closed, isTrue);
    },
  );

  test(
    'explicit occurrence is registered before asynchronous source open',
    () async {
      final entered = _gate();
      final release = _gate();
      host.beforeOpen = () async {
        entered.complete();
        await release.future;
      };
      final occurrence = PlaybackOccurrence(trackId: 'a');
      final loading = engine.loadOccurrence(
        _source('a'),
        occurrence,
        position: const Duration(seconds: 7),
      );
      expect(engine.currentOccurrence, same(occurrence));
      expect(engine.lastPlaybackState.occurrenceToken, same(occurrence.token));
      expect(engine.lastPlaybackState.position, const Duration(seconds: 7));
      await entered.future;
      expect(engine.lastPlaybackState.status, PlaybackStatus.loading);
      release.complete();
      await loading;
      expect(engine.currentOccurrence, same(occurrence));
    },
  );

  test(
    'mismatched occurrence fails before mutating the current source',
    () async {
      await engine.load(_source('a'));
      final previous = engine.currentOccurrence;
      await expectLater(
        engine.loadOccurrence(_source('b'), PlaybackOccurrence(trackId: 'c')),
        throwsArgumentError,
      );
      expect(engine.currentOccurrence, same(previous));
      expect(host.calls.where((call) => call == 'open'), hasLength(1));
    },
  );

  test(
    'ordinary loads of the same track retain distinct occurrence tokens',
    () async {
      await engine.load(_source('a'));
      final first = engine.currentOccurrence;
      await engine.load(_source('a'));
      expect(engine.currentOccurrence!.token, isNot(same(first!.token)));
    },
  );

  test('linear gain uses the cube root of mpv percentage volume', () async {
    await engine.setVolume(0.8);
    await engine.setTransitionGain(0.125);
    expect(host.volumes.last, closeTo(40, 0.000001));
    expect(engine.transitionGainConfirmed, isTrue);
    await engine.setVolume(0.6);
    expect(host.volumes.last, closeTo(30, 0.000001));
    await engine.setTransitionGain(1);
    expect(host.volumes.last, closeTo(60, 0.000001));
  });

  test(
    'mute remains exact zero and unmute keeps the private envelope',
    () async {
      await engine.setTransitionGain(0.125);
      await engine.setMuted(true);
      expect(host.volumes.last, 0);
      await engine.setVolume(0.4);
      await engine.setTransitionGain(0.064);
      expect(host.volumes.last, 0);
      await engine.setMuted(false);
      expect(host.volumes.last, closeTo(16, 0.000001));
    },
  );

  test(
    'equalizer preamp composes with transition gain and user volume',
    () async {
      await engine.setVolume(0.8);
      await engine.setTransitionGain(0.125);
      await engine.equalizerBackend.apply(
        EqualizerSettings(enabled: true, preampDb: -6),
      );
      expect(host.volumes.last, closeTo(40 * math.pow(10, -6 / 60), 0.000001));
      await engine.setTransitionGain(1);
      expect(host.volumes.last, closeTo(80 * math.pow(10, -6 / 60), 0.000001));
    },
  );

  for (final value in [double.nan, double.infinity, -0.01, 1.01]) {
    test(
      'rejects invalid transition amplitude $value without native writes',
      () async {
        await expectLater(engine.setTransitionGain(value), throwsArgumentError);
        expect(host.volumes, isEmpty);
      },
    );
  }

  test(
    'unconfirmed native gain pauses and blocks play until explicit recovery',
    () async {
      host.forcedVolumeReadback = 'not-a-number';
      await expectLater(engine.setTransitionGain(0), throwsStateError);
      expect(engine.transitionGainConfirmed, isFalse);
      expect(host.calls, contains('pause'));
      await expectLater(engine.play(), throwsStateError);
      expect(host.calls.where((call) => call == 'play'), isEmpty);
      host.forcedVolumeReadback = null;
      await engine.setTransitionGain(0);
      expect(engine.transitionGainConfirmed, isTrue);
      await engine.play();
      expect(host.calls.where((call) => call == 'play'), hasLength(1));
    },
  );

  test(
    'a silently rejected gain cannot be mistaken for confirmed silence',
    () async {
      host.forcedVolumeReadback = '70';
      await expectLater(engine.setTransitionGain(0), throwsStateError);
      expect(engine.transitionGainConfirmed, isFalse);
      await expectLater(engine.play(), throwsStateError);
    },
  );

  test(
    'late native gain cannot overwrite newer mute or volume state',
    () async {
      final entered = _gate();
      final release = _gate();
      host.beforeVolume = (_) async {
        if (entered.isCompleted) return;
        entered.complete();
        await release.future;
      };
      final fading = engine.setTransitionGain(0.125);
      await entered.future;
      final volume = engine.setVolume(0.2);
      final muting = engine.setMuted(true);
      release.complete();
      await Future.wait([fading, volume, muting]);
      expect(host.volumes.first, closeTo(35, 0.000001));
      expect(host.volumes.last, 0);
      expect(engine.transitionGainConfirmed, isTrue);
      await engine.setMuted(false);
      expect(host.volumes.last, closeTo(10, 0.000001));
    },
  );

  test('silence requires an exact native zero readback', () async {
    host.forcedVolumeReadback = '0.00001';
    await expectLater(engine.setTransitionGain(0), throwsStateError);
    expect(engine.transitionGainConfirmed, isFalse);
  });

  test('output identity is returned only after native readback', () async {
    expect(await engine.readAudioDeviceId(), 'auto');
    host.properties['audio-device'] = ' wasapi/specific-output ';
    expect(await engine.readAudioDeviceId(), 'wasapi/specific-output');
    host.properties['audio-device'] = ' ';
    await expectLater(engine.readAudioDeviceId(), throwsStateError);
  });

  test(
    'superseded gain is rejected and the newest gain remains authoritative',
    () async {
      final entered = _gate();
      final release = _gate();
      host.beforeVolume = (_) async {
        if (entered.isCompleted) return;
        entered.complete();
        await release.future;
      };
      final first = expectLater(
        engine.setTransitionGain(0.125),
        throwsStateError,
      );
      await entered.future;
      final newest = engine.setTransitionGain(0);
      release.complete();
      await Future.wait([first, newest]);
      expect(host.volumes.last, 0);
      expect(engine.transitionGainConfirmed, isTrue);
    },
  );

  test(
    'play waits for the latest confirmed gain and pause cancels that intent',
    () async {
      await engine.setTransitionGain(0);
      final entered = _gate();
      final release = _gate();
      host.beforeVolume = (_) async {
        entered.complete();
        await release.future;
      };
      final gain = engine.setTransitionGain(1);
      await entered.future;
      final playing = engine.play();
      await engine.pause();
      release.complete();
      await Future.wait([gain, playing]);
      expect(host.calls.where((call) => call == 'play'), isEmpty);
    },
  );

  test(
    'dispose joins an in-flight gain before destroying its native player',
    () async {
      final entered = _gate();
      final release = _gate();
      host.beforeVolume = (_) async {
        entered.complete();
        await release.future;
      };
      final gain = expectLater(engine.setTransitionGain(0), throwsStateError);
      await entered.future;
      final disposal = engine.dispose();
      await Future<void>.delayed(Duration.zero);
      expect(host.calls, isNot(contains('dispose')));
      release.complete();
      await Future.wait([gain, disposal]);
      expect(host.calls.last, 'dispose');
    },
  );

  test('native queue refuses to misrepresent a crossfade plan', () async {
    final from = PlaybackOccurrence(trackId: 'a');
    await engine.loadOccurrence(_source('a'), from);
    await expectLater(
      engine.prepareNext(
        SuccessorPlan(
          planToken: Object(),
          fromOccurrence: from,
          toOccurrence: PlaybackOccurrence(trackId: 'b'),
          source: _source('b'),
          strategy: SuccessorTransitionStrategy.crossfade,
          crossfadeDuration: const Duration(seconds: 2),
        ),
      ),
      throwsStateError,
    );
    expect(engine.currentOccurrence, same(from));
    expect(host.calls.where((call) => call == 'open'), hasLength(1));
  });
}
