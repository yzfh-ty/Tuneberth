import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/features/playback/data/audio_focus_playback_engine.dart';
import 'package:tuneberth/features/playback/domain/audio_focus_session.dart';
import 'package:tuneberth/features/playback/domain/playback_engine.dart';
import 'package:tuneberth/features/playback/domain/playback_source.dart';

class _FakeFocusSession implements AudioFocusSession {
  final interruptionController =
      StreamController<AudioFocusInterruption>.broadcast(sync: true);
  final noisyController = StreamController<void>.broadcast(sync: true);
  final List<String> calls;
  bool granted = true;
  Completer<bool>? pendingFocus;

  _FakeFocusSession(this.calls);

  @override
  Stream<AudioFocusInterruption> get interruptions =>
      interruptionController.stream;

  @override
  Stream<void> get becomingNoisy => noisyController.stream;

  @override
  Future<bool> requestFocus() async {
    calls.add('focus');
    return pendingFocus == null ? granted : await pendingFocus!.future;
  }

  @override
  Future<void> abandonFocus() async => calls.add('abandon');

  void interrupt({required bool begin, bool canResume = true}) {
    interruptionController.add(
      AudioFocusInterruption(begin: begin, canResume: canResume),
    );
  }

  Future<void> dispose() async {
    await interruptionController.close();
    await noisyController.close();
  }
}

class _FakeEngine implements PlaybackEngine {
  _FakeEngine(this.calls);

  final List<String> calls;
  final controller = StreamController<PlaybackState>.broadcast(sync: true);
  PlaybackState state = const PlaybackState(status: PlaybackStatus.idle);
  PlaybackSource? source;
  Duration? loadPosition;
  Duration? seekPosition;
  double? volume;
  bool? muted;
  String? device;
  bool disposed = false;
  bool failLoad = false;

  void emit(PlaybackStatus status) {
    state = state.copyWith(status: status);
    controller.add(state);
  }

  @override
  Stream<PlaybackState> get states => controller.stream;

  @override
  Future<void> load(
    PlaybackSource source, {
    Duration position = Duration.zero,
  }) async {
    if (failLoad) throw StateError('Cannot load source');
    this.source = source;
    loadPosition = position;
    state = PlaybackState(
      status: PlaybackStatus.paused,
      trackId: source.trackId,
      position: position,
    );
    controller.add(state);
  }

  @override
  Future<void> play() async {
    calls.add('play');
    emit(PlaybackStatus.playing);
  }

  @override
  Future<void> pause() async {
    calls.add('pause');
    emit(PlaybackStatus.paused);
  }

  @override
  Future<void> stop() async {
    calls.add('stop');
    emit(PlaybackStatus.idle);
  }

  @override
  Future<void> seek(Duration position) async => seekPosition = position;

  @override
  Future<void> setVolume(double volume) async => this.volume = volume;

  @override
  Future<void> setMuted(bool muted) async => this.muted = muted;

  @override
  Future<List<AudioOutputDeviceInfo>> listAudioDevices() async => const [
    AudioOutputDeviceInfo(id: 'auto', label: 'Default'),
  ];

  @override
  Future<void> setAudioDevice(String deviceId) async => device = deviceId;

  @override
  Future<void> dispose() async {
    disposed = true;
    await controller.close();
  }
}

Future<void> _settle() => Future<void>.delayed(Duration.zero);

void main() {
  late List<String> calls;
  late _FakeFocusSession session;
  late _FakeEngine player;
  late AudioFocusPlaybackEngine engine;

  setUp(() {
    calls = [];
    session = _FakeFocusSession(calls);
    player = _FakeEngine(calls);
    engine = AudioFocusPlaybackEngine(engine: player, session: session);
  });

  tearDown(() async {
    await engine.dispose();
    await session.dispose();
  });

  test(
    'obtains focus before play and does not play when focus is denied',
    () async {
      session.granted = false;
      await expectLater(engine.play(), throwsStateError);
      expect(calls, ['focus']);

      session.granted = true;
      await engine.play();
      expect(calls, ['focus', 'focus', 'play']);
    },
  );

  test(
    'temporary interruption pauses and resumes after focus returns',
    () async {
      await engine.play();
      session.interrupt(begin: true);
      await _settle();
      expect(calls, ['focus', 'play', 'pause']);

      session.interrupt(begin: false);
      await _settle();
      expect(calls, ['focus', 'play', 'pause', 'focus', 'play']);
    },
  );

  test(
    'temporary interruption while buffering resumes requested playback',
    () async {
      await engine.play();
      player.emit(PlaybackStatus.loading);
      session.interrupt(begin: true);
      await _settle();
      expect(calls.last, 'pause');

      session.interrupt(begin: false);
      await _settle();
      expect(calls, ['focus', 'play', 'pause', 'focus', 'play']);
    },
  );

  test('permanent focus loss never automatically resumes', () async {
    await engine.play();
    session.interrupt(begin: true, canResume: false);
    await _settle();
    session.interrupt(begin: false);
    await _settle();
    expect(calls.where((call) => call == 'play').length, 1);

    // Explicit playback can request focus again after permanent loss.
    await engine.play();
    expect(calls.last, 'play');
  });

  test(
    'an interruption ending without permission to resume stays paused',
    () async {
      await engine.play();
      session.interrupt(begin: true);
      await _settle();
      session.interrupt(begin: false, canResume: false);
      await _settle();
      expect(calls.where((call) => call == 'play').length, 1);
    },
  );

  test(
    'manual pause during an interruption cancels automatic resume',
    () async {
      await engine.play();
      session.interrupt(begin: true);
      await engine.pause();
      session.interrupt(begin: false);
      await _settle();
      expect(calls.where((call) => call == 'play').length, 1);
      expect(calls.last, 'abandon');
    },
  );

  test(
    'an interruption while already paused does not start playback',
    () async {
      await engine.play();
      await engine.pause();
      session.interrupt(begin: true);
      session.interrupt(begin: false);
      await _settle();
      expect(calls.where((call) => call == 'play').length, 1);
      expect(calls, contains('abandon'));
    },
  );

  test('manual stop during an interruption cancels automatic resume', () async {
    await engine.play();
    session.interrupt(begin: true);
    await engine.stop();
    session.interrupt(begin: false);
    await _settle();
    expect(calls.where((call) => call == 'play').length, 1);
    expect(calls, contains('stop'));
    expect(calls.last, 'abandon');
  });

  test('a new play request after a queued stop is preserved', () async {
    await engine.play();
    final stopping = engine.stop();
    final playing = engine.play();
    await Future.wait([stopping, playing]);
    expect(calls.last, 'play');
    expect(calls.where((call) => call == 'play').length, 2);
  });

  test(
    'an interruption after playback completed does not restart it',
    () async {
      await engine.play();
      player.emit(PlaybackStatus.completed);
      session.interrupt(begin: true);
      session.interrupt(begin: false);
      await _settle();
      expect(calls.where((call) => call == 'play').length, 1);
      expect(calls, contains('abandon'));
    },
  );

  for (final terminal in [PlaybackStatus.completed, PlaybackStatus.error]) {
    test(
      '$terminal releases focus without waiting for a manual stop',
      () async {
        await engine.play();
        player.emit(terminal);
        await _settle();

        expect(calls, ['focus', 'play', 'abandon']);
        session.interrupt(begin: true);
        session.interrupt(begin: false);
        await _settle();
        expect(calls.where((call) => call == 'play').length, 1);
      },
    );
  }

  test('queued terminal cleanup preserves a newer play intent', () async {
    await engine.play();
    player.emit(PlaybackStatus.completed);
    await engine.play();
    await _settle();

    expect(calls, ['focus', 'play', 'focus', 'play']);
  });

  test(
    'a failed load releases old focus and leaves later playback usable',
    () async {
      await engine.play();
      player.failLoad = true;
      final failing = engine.load(
        PlaybackSource(trackId: 'local:failed', uri: Uri.file('/failed.flac')),
      );
      // A successor is allowed to queue while the earlier load is failing.
      final playing = engine.play();
      await expectLater(failing, throwsStateError);
      await playing;

      expect(calls, ['focus', 'play', 'abandon', 'focus', 'play']);
    },
  );

  test(
    'late terminal events from another track cannot abandon current focus',
    () async {
      final firstSource = PlaybackSource(
        trackId: 'local:first',
        uri: Uri.file('/first.flac'),
      );
      final nextSource = PlaybackSource(
        trackId: 'local:next',
        uri: Uri.file('/next.flac'),
      );
      await engine.load(firstSource);
      await engine.play();
      final loading = engine.load(nextSource);
      player.controller.add(
        const PlaybackState(
          status: PlaybackStatus.completed,
          trackId: 'local:first',
        ),
      );
      await loading;
      await engine.play();
      player.controller.add(
        const PlaybackState(
          status: PlaybackStatus.error,
          trackId: 'local:first',
        ),
      );
      await _settle();

      expect(calls, ['focus', 'play', 'focus', 'play']);
      session.interrupt(begin: true);
      session.interrupt(begin: false);
      await _settle();
      expect(calls.where((call) => call == 'play').length, 3);
    },
  );

  test(
    'headphone disconnection pauses and cancels interruption resume',
    () async {
      await engine.play();
      session.interrupt(begin: true);
      session.noisyController.add(null);
      await _settle();
      session.interrupt(begin: false);
      await _settle();
      expect(calls.where((call) => call == 'play').length, 1);
      expect(calls.last, 'abandon');
    },
  );

  test('manual pause while focus is pending prevents late playback', () async {
    session.pendingFocus = Completer<bool>();
    final playing = engine.play();
    await _settle();
    final pausing = engine.pause();
    session.pendingFocus!.complete(true);
    await Future.wait([playing, pausing]);
    expect(calls, isNot(contains('play')));
    expect(calls.last, 'abandon');
  });

  test('fast interruption during a focus request resumes only once', () async {
    session.pendingFocus = Completer<bool>();
    final playing = engine.play();
    await _settle();
    session.interrupt(begin: true);
    session.interrupt(begin: false);
    session.pendingFocus!.complete(true);
    await playing;
    await _settle();
    expect(calls.where((call) => call == 'play').length, 1);
  });

  test('automatic resume denied focus reports a playback error', () async {
    final states = <PlaybackState>[];
    final subscription = engine.states.listen(states.add);
    addTearDown(subscription.cancel);
    await engine.play();
    session.interrupt(begin: true);
    await _settle();
    session.granted = false;
    session.interrupt(begin: false);
    await _settle();
    expect(calls.where((call) => call == 'play').length, 1);
    expect(states.last.status, PlaybackStatus.error);
    expect(states.last.errorMessage, contains('音频焦点'));
  });

  test(
    'passes source, seek, volume, mute, device, and states through',
    () async {
      final states = <PlaybackState>[];
      final subscription = engine.states.listen(states.add);
      addTearDown(subscription.cancel);
      final source = PlaybackSource(
        trackId: 'local:track',
        uri: Uri.file('/music/track.flac'),
      );
      await engine.load(source, position: const Duration(seconds: 12));
      await engine.seek(const Duration(seconds: 24));
      await engine.setVolume(0.4);
      await engine.setMuted(true);
      await engine.setAudioDevice('speaker');
      final devices = await engine.listAudioDevices();
      await _settle();
      expect(player.source, same(source));
      expect(player.loadPosition, const Duration(seconds: 12));
      expect(player.seekPosition, const Duration(seconds: 24));
      expect(player.volume, 0.4);
      expect(player.muted, isTrue);
      expect(player.device, 'speaker');
      expect(devices.single.id, 'auto');
      expect(states.single.trackId, 'local:track');
    },
  );

  test(
    'dispose cancels subscriptions and abandons focus exactly once',
    () async {
      await engine.play();
      await engine.dispose();
      final callsAfterDispose = List<String>.of(calls);
      expect(calls.last, 'abandon');
      expect(player.disposed, isTrue);
      expect(session.interruptionController.hasListener, isFalse);
      expect(session.noisyController.hasListener, isFalse);
      session.interrupt(begin: true);
      session.interrupt(begin: false);
      session.noisyController.add(null);
      await engine.dispose();
      await _settle();
      expect(calls, callsAfterDispose);
    },
  );

  test('dispose while acquiring focus prevents late playback', () async {
    session.pendingFocus = Completer<bool>();
    final playing = engine.play();
    await _settle();
    final disposing = engine.dispose();
    session.pendingFocus!.complete(true);
    await Future.wait([playing, disposing]);
    expect(calls, isNot(contains('play')));
    expect(player.disposed, isTrue);
    expect(calls.last, 'abandon');
  });
}
