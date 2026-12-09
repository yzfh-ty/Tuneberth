import 'dart:async';

import 'package:audio_service_mpris/metadata.dart';
import 'package:audio_service_platform_interface/audio_service_platform_interface.dart';
import 'package:dbus/dbus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/features/playback/data/linux_audio_service_platform.dart';

class _FakeBus extends DBusClient {
  _FakeBus() : super(DBusAddress('unix:path=/test/not-connected'));

  final calls = <String>[];
  final signals = <(String, List<DBusValue>)>[];
  DBusObject? object;
  DBusRequestNameReply reply = DBusRequestNameReply.primaryOwner;
  Completer<void>? registerGate;
  Completer<void>? nameGate;
  Completer<void>? signalGate;
  Object? registerError;
  Object? unregisterError;
  Object? releaseError;
  Object? Function(String name, List<DBusValue> values)? signalFailure;

  @override
  Future<void> registerObject(DBusObject object) async {
    calls.add('register');
    this.object = object;
    // Match DBusClient's partial registration before its first connect await.
    // Every network-facing method is overridden, so no real bus is opened.
    object.client = this;
    await registerGate?.future;
    final error = registerError;
    if (error != null) throw error;
  }

  @override
  Future<DBusRequestNameReply> requestName(
    String name, {
    Set<DBusRequestNameFlag> flags = const {},
  }) async {
    calls.add('acquire:$name');
    await nameGate?.future;
    return reply;
  }

  @override
  Future<void> unregisterObject(DBusObject object) async {
    calls.add('unregister');
    final error = unregisterError;
    if (error != null) throw error;
    this.object = null;
  }

  @override
  Future<DBusReleaseNameReply> releaseName(String name) async {
    calls.add('release:$name');
    final error = releaseError;
    if (error != null) throw error;
    return DBusReleaseNameReply.released;
  }

  @override
  Future<void> emitSignal({
    String? destination,
    required DBusObjectPath path,
    required String interface,
    required String name,
    Iterable<DBusValue> values = const [],
  }) async {
    final snapshot = List<DBusValue>.of(values);
    signals.add((name, snapshot));
    await signalGate?.future;
    final error = signalFailure?.call(name, snapshot);
    if (error != null) throw error;
  }

  @override
  Future<void> close() async => calls.add('close');
}

class _Callbacks implements AudioHandlerCallbacks {
  final controls = <String>[];
  final seeks = <Duration>[];
  final rates = <double>[];
  bool failRate = false;
  Completer<void>? nextGate;
  Completer<void>? nextEntered;

  @override
  Future<void> setSpeed(SetSpeedRequest request) async {
    rates.add(request.speed);
    if (failRate) throw StateError('Injected native or preference failure');
  }

  @override
  Future<void> stop(StopRequest request) async => controls.add('stop');

  @override
  Future<void> play(PlayRequest request) async => controls.add('play');

  @override
  Future<void> pause(PauseRequest request) async => controls.add('pause');

  @override
  Future<void> skipToNext(SkipToNextRequest request) async {
    controls.add('next');
    if (!(nextEntered?.isCompleted ?? true)) nextEntered!.complete();
    await nextGate?.future;
  }

  @override
  Future<void> skipToPrevious(SkipToPreviousRequest request) async =>
      controls.add('previous');

  @override
  Future<void> seek(SeekRequest request) async => seeks.add(request.position);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late _FakeBus bus;
  late _Callbacks callbacks;
  late LinuxAudioServicePlatform platform;
  late DateTime now;
  late List<Object> errors;

  const controls = [
    MediaControlMessage(
      androidIcon: 'drawable/play',
      label: 'Play',
      action: MediaActionMessage.play,
    ),
    MediaControlMessage(
      androidIcon: 'drawable/pause',
      label: 'Pause',
      action: MediaActionMessage.pause,
    ),
    MediaControlMessage(
      androidIcon: 'drawable/next',
      label: 'Next',
      action: MediaActionMessage.skipToNext,
    ),
  ];

  Future<void> configure() => platform.configure(
    ConfigureRequest(
      config: AudioServiceConfigMessage(
        androidNotificationChannelName: 'Tuneberth',
      ),
    ),
  );

  Future<void> setTrack([String id = '115:音乐/file.flac']) =>
      platform.setMediaItem(
        SetMediaItemRequest(
          mediaItem: MediaItemMessage(
            id: id,
            title: 'Track',
            artist: 'Artist',
            duration: const Duration(minutes: 3),
          ),
        ),
      );

  Future<void> setState({
    bool playing = true,
    Duration position = const Duration(seconds: 10),
    AudioProcessingStateMessage processing = AudioProcessingStateMessage.ready,
    double speed = 1,
    bool rateControl = false,
  }) => platform.setState(
    SetStateRequest(
      state: PlaybackStateMessage(
        playing: playing,
        processingState: processing,
        controls: controls,
        systemActions: {
          MediaActionMessage.seek,
          if (rateControl) MediaActionMessage.setSpeed,
        },
        speed: speed,
        updatePosition: position,
        updateTime: now,
      ),
    ),
  );

  setUp(() {
    bus = _FakeBus();
    callbacks = _Callbacks();
    now = DateTime.utc(2026, 12, 3);
    errors = [];
    platform = LinuxAudioServicePlatform(
      clientFactory: () => bus,
      clock: () => now,
      onError: (error, _) => errors.add(error),
    );
    platform.setHandlerCallbacks(callbacks);
  });

  tearDown(() => platform.close());

  test(
    'registers an MPRIS object and closes every bus resource once',
    () async {
      await configure();
      expect(bus.object, same(platform.player));
      expect(bus.object!.path.value, '/org/mpris/MediaPlayer2');
      expect(bus.calls.first, 'register');
      expect(
        bus.calls[1],
        startsWith('acquire:org.mpris.MediaPlayer2.tuneberth.'),
      );
      await platform.close();
      expect(bus.calls[2], 'unregister');
      expect(
        bus.calls[3],
        startsWith('release:org.mpris.MediaPlayer2.tuneberth.'),
      );
      expect(bus.calls[4], 'close');
      expect(platform.player, isNull);
      await platform.close();
      expect(bus.calls.length, 5);
    },
  );

  test('name-acquisition failure unregisters and closes the bus', () async {
    bus.reply = DBusRequestNameReply.exists;
    await expectLater(configure(), throwsStateError);
    expect(bus.calls, contains('unregister'));
    expect(bus.calls.last, 'close');
    expect(platform.player, isNull);
    expect(errors, hasLength(1));
  });

  test('concurrent configure calls wait for the same registration', () async {
    bus.registerGate = Completer<void>();
    final first = configure();
    final second = configure();
    expect(second, same(first));
    await Future<void>.delayed(Duration.zero);
    expect(bus.calls, ['register']);
    expect(platform.player!.getCanControl().value, isFalse);
    bus.registerGate!.complete();
    await Future.wait([first, second]);
    expect(bus.calls.where((call) => call == 'register'), hasLength(1));
    expect(
      bus.calls.where((call) => call.startsWith('acquire:')),
      hasLength(1),
    );
    expect(platform.player!.getCanControl().value, isTrue);
  });

  test('publications wait for configuration to finish', () async {
    bus.registerGate = Completer<void>();
    final configuring = configure();
    final publishing = setTrack();
    await Future<void>.delayed(Duration.zero);
    expect(bus.signals, isEmpty);
    bus.registerGate!.complete();
    await Future.wait([configuring, publishing]);
    expect(bus.signals, isNotEmpty);
  });

  test('partial registration failure detaches and closes its bus', () async {
    final failure = StateError('register failed after attachment');
    bus.registerError = failure;
    final configuring = configure();
    final player = platform.player!;
    await expectLater(configuring, throwsA(same(failure)));
    expect(bus.calls, ['register', 'unregister', 'close']);
    expect(player.client, isNull);
    expect(player.getCanControl().value, isFalse);
    expect(platform.player, isNull);
    expect(errors, [failure]);
    await expectLater(configure(), throwsStateError);
  });

  for (final duringNameRequest in [false, true]) {
    test(
      'close owns late ${duringNameRequest ? 'name acquisition' : 'registration'} cleanup',
      () async {
        final gate = Completer<void>();
        if (duringNameRequest) {
          bus.nameGate = gate;
        } else {
          bus.registerGate = gate;
        }
        final configuring = expectLater(configure(), throwsStateError);
        await Future<void>.delayed(Duration.zero);
        final player = platform.player!;
        var closed = false;
        final closing = platform.close().then((_) => closed = true);
        await Future<void>.delayed(Duration.zero);
        expect(closed, isFalse);
        expect(player.getCanControl().value, isFalse);
        expect(bus.signals, isEmpty);
        gate.complete();
        await configuring;
        await closing;
        expect(platform.player, isNull);
        expect(player.client, isNull);
        expect(bus.calls, contains('unregister'));
        expect(bus.calls.last, 'close');
        expect(
          bus.calls.any((call) => call.startsWith('release:')),
          duringNameRequest,
        );
        expect(errors, isEmpty);
      },
    );
  }

  for (final failUnregister in [false, true]) {
    test(
      '${failUnregister ? 'unregister' : 'release'} failure still closes the bus',
      () async {
        final failingBus = _FakeBus();
        final failure = StateError('cleanup failed');
        final session = LinuxAudioServicePlatform(
          clientFactory: () => failingBus,
        );
        await session.configure(
          ConfigureRequest(config: AudioServiceConfigMessage()),
        );
        final player = session.player!;
        if (failUnregister) {
          failingBus.unregisterError = failure;
        } else {
          failingBus.releaseError = failure;
        }
        final closing = session.close();
        expect(session.close(), same(closing));
        await expectLater(closing, throwsA(same(failure)));
        expect(failingBus.calls.last, 'close');
        expect(
          failingBus.calls.any((call) => call.startsWith('release:')),
          isTrue,
        );
        expect(player.client, isNull);
        expect(session.player, isNull);
      },
    );
  }

  test(
    'configuration error is preserved when partial cleanup also fails',
    () async {
      final failingBus = _FakeBus();
      final configurationFailure = StateError('configuration failed');
      final cleanupFailure = StateError('unregister failed');
      failingBus.registerError = configurationFailure;
      failingBus.unregisterError = cleanupFailure;
      final failures = <Object>[];
      final session = LinuxAudioServicePlatform(
        clientFactory: () => failingBus,
        onError: (error, _) => failures.add(error),
      );
      await expectLater(
        session.configure(
          ConfigureRequest(config: AudioServiceConfigMessage()),
        ),
        throwsA(same(configurationFailure)),
      );
      expect(failingBus.object!.client, isNull);
      expect(failingBus.calls.last, 'close');
      expect(failures, [configurationFailure, cleanupFailure]);
      await expectLater(session.close(), throwsA(same(cleanupFailure)));
    },
  );

  test(
    'a fresh delegate can configure after a failed delegate is released',
    () async {
      bus.reply = DBusRequestNameReply.exists;
      await expectLater(configure(), throwsStateError);
      final nextBus = _FakeBus();
      final next = LinuxAudioServicePlatform(clientFactory: () => nextBus);
      next.setHandlerCallbacks(callbacks);
      try {
        await next.configure(
          ConfigureRequest(config: AudioServiceConfigMessage()),
        );
        await next.player!.doStop();
        expect(callbacks.controls, ['stop']);
        expect(nextBus.calls.where((call) => call == 'register'), hasLength(1));
      } finally {
        await next.close();
      }
    },
  );

  test('media, state and clear wait for all of their signals', () async {
    await configure();
    for (final publish in <Future<void> Function()>[
      setTrack,
      () => setState(),
      () => platform.stopService(const StopServiceRequest()),
    ]) {
      bus.signalGate = Completer<void>();
      var completed = false;
      final publishing = publish().then((_) => completed = true);
      await Future<void>.delayed(Duration.zero);
      expect(completed, isFalse);
      bus.signalGate!.complete();
      await publishing;
      expect(completed, isTrue);
    }
  });

  for (final property in ['Metadata', 'PlaybackStatus', 'CanSeek']) {
    test(
      '$property failure is awaited and reported without poisoning updates',
      () async {
        await configure();
        await setTrack();
        await setState();
        final failure = StateError('$property publish failed');
        bus.signalFailure = (name, values) =>
            name == 'PropertiesChanged' &&
                values[1].asStringVariantDict().containsKey(property)
            ? failure
            : null;
        await expectLater(
          property == 'Metadata'
              ? setTrack('local:new')
              : setState(playing: false),
          throwsA(same(failure)),
        );
        expect(errors, [failure]);
        bus.signalFailure = null;
        await setTrack('local:recovered');
        await setState();
      },
    );
  }

  test('clear publication errors reach its caller', () async {
    await configure();
    await setTrack();
    await setState();
    final failure = StateError('clear metadata failed');
    bus.signalFailure = (name, values) =>
        name == 'PropertiesChanged' &&
            values[1].asStringVariantDict().containsKey('Metadata')
        ? failure
        : null;
    await expectLater(
      platform.stopService(const StopServiceRequest()),
      throwsA(same(failure)),
    );
    expect(errors, [failure]);
  });

  test('discarded upstream and direct signal Futures report safely', () async {
    await configure();
    final failure = StateError('async signal failed');
    bus.signalFailure = (_, _) => failure;
    final player = platform.player!;
    player.playbackState = 'Playing';
    player.metadata = Metadata(title: 'Direct upstream setter');
    player.emitPropertiesChanged('test.interface');
    player.emitSignal('test.interface', 'DirectSignal');
    await player.drainSignals();
    await Future<void>.delayed(Duration.zero);
    expect(errors, [failure, failure, failure, failure]);
  });

  test(
    'throwing health observer cannot leak an unhandled signal failure',
    () async {
      final failingBus = _FakeBus();
      final session = LinuxAudioServicePlatform(
        clientFactory: () => failingBus,
        onError: (_, _) => throw StateError('observer failed'),
      );
      try {
        await session.configure(
          ConfigureRequest(config: AudioServiceConfigMessage()),
        );
        final failure = StateError('signal failed');
        failingBus.signalFailure = (_, _) => failure;
        session.player!.playbackState = 'Playing';
        await session.player!.drainSignals();
        await Future<void>.delayed(Duration.zero);
      } finally {
        await session.close();
      }
    },
  );

  test(
    'Seeked publication failure returns a D-Bus error and reports health',
    () async {
      await configure();
      await setTrack();
      await setState();
      final failure = StateError('Seeked failed');
      bus.signalFailure = (name, _) => name == 'Seeked' ? failure : null;
      final result = await platform.player!.doSeek(1000000);
      expect(result, isA<DBusMethodErrorResponse>());
      expect(callbacks.seeks, [const Duration(seconds: 11)]);
      expect(errors, [failure]);
    },
  );

  test(
    'close drains a pending signal and prevents queued or later publication',
    () async {
      await configure();
      await setTrack();
      await setState();
      final player = platform.player!;
      bus.signalGate = Completer<void>();
      final publishing = setState(playing: false);
      await Future<void>.delayed(Duration.zero);
      final sent = bus.signals.length;
      var closed = false;
      final closing = platform.close().then((_) => closed = true);
      await Future<void>.delayed(Duration.zero);
      expect(closed, isFalse);
      await player.emitSignal('test.interface', 'AfterRetirement');
      expect(bus.signals.length, sent);
      bus.signalGate!.complete();
      await publishing;
      await closing;
      expect(bus.signals.length, sent);
      await expectLater(setState(), throwsStateError);
      await expectLater(setTrack(), throwsStateError);
      await expectLater(
        platform.stopService(const StopServiceRequest()),
        throwsStateError,
      );
      await expectLater(player.clear(), throwsStateError);
      expect(bus.signals.length, sent);
    },
  );

  test('Stop forwards to the audio handler', () async {
    await configure();
    await platform.player!.doStop();
    expect(callbacks.controls, ['stop']);
  });

  test('Seek is relative to the extrapolated playing position', () async {
    await configure();
    await setTrack();
    await setState();
    now = now.add(const Duration(seconds: 5));
    expect(platform.player!.getPosition().value, 15000000);
    await platform.player!.doSeek(2000000);
    expect(callbacks.seeks, [const Duration(seconds: 17)]);
    await platform.player!.doSeek(-30000000);
    expect(callbacks.seeks.last, Duration.zero);
    await platform.player!.doSeek(999000000);
    expect(callbacks.seeks.last, const Duration(minutes: 3));
  });

  test(
    'MPRIS rate, bounds, commands and timeline use the confirmed speed',
    () async {
      await configure();
      await setTrack();
      await setState(speed: 1.5, rateControl: true);
      final player = platform.player!;
      expect(player.getRate().value, 1.5);
      expect(player.getMinimumRate().value, 0.5);
      expect(player.getMaximumRate().value, 2);
      now = now.add(const Duration(seconds: 4));
      expect(player.getPosition().value, 16000000);
      expect(await player.setRate(2), isA<DBusMethodSuccessResponse>());
      expect(callbacks.rates, [2]);
      expect(player.getRate().value, 1.5);
      expect(await player.setRate(double.nan), isA<DBusMethodErrorResponse>());
      expect(await player.setRate(2.5), isA<DBusMethodErrorResponse>());
      await setState(speed: 2);
      expect(player.getRate().value, 2);
      expect(await player.setRate(1.5), isA<DBusMethodErrorResponse>());
      await setState(speed: double.nan);
      expect(player.getRate().value, 1);
    },
  );

  test(
    'failed MPRIS rate request replies without changing confirmed timeline',
    () async {
      await configure();
      await setTrack();
      await setState(speed: 1.5, rateControl: true);
      final player = platform.player!;
      callbacks.failRate = true;
      now = now.add(const Duration(seconds: 4));
      final response = await player.setProperty(
        'org.mpris.MediaPlayer2.Player',
        'Rate',
        const DBusDouble(2),
      );
      expect(response, isA<DBusMethodErrorResponse>());
      expect(
        (response as DBusMethodErrorResponse).errorName,
        'org.freedesktop.DBus.Error.Failed',
      );
      expect(callbacks.rates, [2]);
      expect(player.getRate().value, 1.5);
      expect(player.getPosition().value, 16000000);
      now = now.add(const Duration(seconds: 2));
      expect(player.getPosition().value, 19000000);
      callbacks.failRate = false;
      expect(await player.setRate(2), isA<DBusMethodSuccessResponse>());
      expect(callbacks.rates, [2, 2]);
    },
  );

  test('paused and buffering positions are not extrapolated', () async {
    await configure();
    await setTrack();
    await setState(playing: false);
    now = now.add(const Duration(minutes: 1));
    expect(platform.player!.getPosition().value, 10000000);
    await setState(processing: AudioProcessingStateMessage.buffering);
    now = now.add(const Duration(seconds: 8));
    expect(platform.player!.getPosition().value, 10000000);
  });

  test('metadata has a valid stable object-path track ID', () async {
    await configure();
    await setTrack();
    final firstPath = platform.player!.trackPath;
    final values = platform.player!.getMetadata().asStringVariantDict();
    expect(values['mpris:trackid'], isA<DBusObjectPath>());
    expect(values['mpris:trackid']!.asObjectPath().value, firstPath);
    expect(values['xesam:title']!.asString(), 'Track');
    expect(values['mpris:length']!.asInt64(), 180000000);
    expect(values.containsKey('mpris:artUrl'), isFalse);
    await setTrack();
    expect(platform.player!.trackPath, firstPath);
    await setTrack('local:different');
    expect(platform.player!.trackPath, isNot(firstPath));
  });

  test('typed SetPosition dispatch uses the actual object path and preserves stale guards', () async {
    await configure();
    await setTrack();
    await setState();
    final player = platform.player!;
    final path = player.trackPath!;
    Future<DBusMethodResponse> dispatch(DBusValue track) =>
        player.handleMethodCall(
          DBusMethodCall(
            sender: ':test-client',
            interface: 'org.mpris.MediaPlayer2.Player',
            name: 'SetPosition',
            values: [track, const DBusInt64(25000000)],
          ),
        );
    expect(
      await dispatch(DBusObjectPath(path)),
      isA<DBusMethodSuccessResponse>(),
    );
    expect(callbacks.seeks, [const Duration(seconds: 25)]);
    expect(player.currentPosition, const Duration(seconds: 25));
    expect(
      await dispatch(DBusObjectPath('/stale/track')),
      isA<DBusMethodSuccessResponse>(),
    );
    expect(callbacks.seeks, hasLength(1));
    expect(
      (await dispatch(DBusString(path)) as DBusMethodErrorResponse).errorName,
      'org.freedesktop.DBus.Error.InvalidArgs',
    );
    expect(callbacks.seeks, hasLength(1));
  });

  test(
    'new metadata and loading revoke old seek while Next waits its callback',
    () async {
      await configure();
      await setTrack('old-track');
      await setState();
      final player = platform.player!;
      expect(player.getCanSeek().value, isTrue);
      callbacks.nextGate = Completer<void>();
      callbacks.nextEntered = Completer<void>();
      var ack = false;
      final next = player
          .handleMethodCall(
            const DBusMethodCall(
              sender: ':test-client',
              interface: 'org.mpris.MediaPlayer2.Player',
              name: 'Next',
            ),
          )
          .then((response) {
            ack = true;
            return response;
          });
      await callbacks.nextEntered!.future;
      expect(ack, isFalse);
      await setTrack('new-track');
      final newPath = player.trackPath!;
      expect(player.getCanSeek().value, isFalse);
      Future<DBusMethodResponse> seek() => player.handleMethodCall(
        DBusMethodCall(
          sender: ':test-client',
          interface: 'org.mpris.MediaPlayer2.Player',
          name: 'SetPosition',
          values: [DBusObjectPath(newPath), const DBusInt64(25000000)],
        ),
      );
      expect(await seek(), isA<DBusMethodSuccessResponse>());
      expect(callbacks.seeks, isEmpty);
      // Even a legacy loading message that includes Seek must not advertise it.
      await setState(processing: AudioProcessingStateMessage.loading);
      expect(player.getCanSeek().value, isFalse);
      callbacks.nextGate!.complete();
      expect(await next, isA<DBusMethodSuccessResponse>());
      expect(player.getCanSeek().value, isFalse);
      await setState(
        playing: false,
        processing: AudioProcessingStateMessage.ready,
      );
      expect(player.getCanSeek().value, isTrue);
      expect(await seek(), isA<DBusMethodSuccessResponse>());
      expect(callbacks.seeks, [const Duration(seconds: 25)]);
      expect(player.currentPosition, const Duration(seconds: 25));
    },
  );

  test('SetPosition ignores stale tracks and invalid positions', () async {
    await configure();
    await setTrack();
    await setState();
    final path = platform.player!.trackPath!;
    await platform.player!.doSetPosition('/stale/track', 2000000);
    await platform.player!.doSetPosition(path, -1);
    await platform.player!.doSetPosition(path, 181000000);
    expect(callbacks.seeks, isEmpty);
    await platform.player!.doSetPosition(path, 25000000);
    expect(callbacks.seeks, [const Duration(seconds: 25)]);
  });

  test(
    'capabilities reflect current controls and system seek support',
    () async {
      await configure();
      await setTrack();
      await setState();
      final player = platform.player!;
      expect(player.getCanPlay().value, isTrue);
      expect(player.getCanPause().value, isTrue);
      expect(player.getCanGoNext().value, isTrue);
      expect(player.getCanGoPrevious().value, isFalse);
      expect(player.getCanSeek().value, isTrue);
      await player.doPlay();
      await player.doPlayPause();
      await player.doNext();
      await player.doPrevious();
      expect(callbacks.controls, ['play', 'pause', 'next']);
      await platform.setState(SetStateRequest(state: PlaybackStateMessage()));
      expect(player.getCanSeek().value, isFalse);
      expect(player.getCanGoNext().value, isFalse);
      await player.doSeek(1000000);
      expect(callbacks.seeks, isEmpty);
    },
  );

  test('stopService clears media, capability, and position', () async {
    await configure();
    await setTrack();
    await setState();
    await platform.stopService(const StopServiceRequest());
    final player = platform.player!;
    expect(player.playbackState, 'Stopped');
    expect(player.trackPath, isNull);
    expect(player.getCanSeek().value, isFalse);
    expect(player.getCanPlay().value, isFalse);
    expect(player.getPosition().value, 0);
    expect(player.getMetadata().asStringVariantDict()['mpris:trackid'], isNull);
  });

  test('closed session stops accepting media commands', () async {
    await configure();
    await setTrack();
    await setState();
    final player = platform.player!;
    await platform.close();
    await player.doStop();
    await player.doSeek(1000000);
    expect(callbacks.controls, isEmpty);
    expect(callbacks.seeks, isEmpty);
    expect(player.getCanControl().value, isFalse);
  });

  test('unsupported OpenUri and volume report explicit errors', () async {
    await configure();
    expect(
      await platform.player!.doOpenUri('file:///music.flac'),
      isA<DBusMethodErrorResponse>(),
    );
    expect(
      await platform.player!.setVolume(0.5),
      isA<DBusMethodErrorResponse>(),
    );
  });
}
