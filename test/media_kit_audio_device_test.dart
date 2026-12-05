import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart';
import 'package:tuneberth/features/playback/data/media_kit_playback_engine.dart';

final class _NativeHost implements NativePlayer {
  final devices = <AudioDevice>[
    const AudioDevice('auto', 'Automatic selection'),
    const AudioDevice('wasapi/headphones', '测试耳机'),
  ];
  String device = 'auto';
  String? forcedReadback;
  bool ignoreDeviceWrite = false;
  int? countOverride;
  int deviceWrites = 0;
  bool paused = false;

  // Deliberately stale: the production adapter must query the native list.
  @override
  PlayerState get state => const PlayerState(audioDevices: []);
  @override
  PlayerConfiguration get configuration => const PlayerConfiguration();
  @override
  PlayerStream get stream => _Streams();

  @override
  Future<String> getProperty(
    String property, {
    bool waitForInitialization = true,
  }) async {
    if (property == 'audio-device') return forcedReadback ?? device;
    if (property == 'audio-device-list/count') {
      return '${countOverride ?? devices.length}';
    }
    final match = RegExp(r'^audio-device-list/(\d+)/(name|description)$')
        .firstMatch(property);
    if (match != null) {
      final entry = devices[int.parse(match.group(1)!)];
      return match.group(2) == 'name' ? entry.name : entry.description;
    }
    throw StateError('Unexpected property');
  }

  @override
  Future<void> setAudioDevice(
    AudioDevice value, {
    bool synchronized = true,
  }) async {
    deviceWrites++;
    if (!ignoreDeviceWrite) device = value.name;
  }

  @override
  Future<void> pause({bool synchronized = true}) async => paused = true;
  @override
  Future<void> dispose({bool synchronized = true}) async {}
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

void main() {
  late _NativeHost host;
  late MediaKitPlaybackEngine engine;
  setUp(() {
    host = _NativeHost();
    engine = MediaKitPlaybackEngine(player: Player(platformPlayer: host));
    addTearDown(engine.dispose);
  });

  test('enumerates native devices despite an empty plugin snapshot', () async {
    final devices = await engine.listAudioDevices();
    expect(devices.map((value) => value.id), ['auto', 'wasapi/headphones']);
    expect(devices.first.label, '系统默认输出设备');
    expect(devices.last.label, '测试耳机');
  });

  test('sets a listed device and confirms the native property', () async {
    await engine.setAudioDevice('wasapi/headphones');
    expect(await engine.readAudioDeviceId(), 'wasapi/headphones');
    expect(host.deviceWrites, 1);
  });

  test('rejects a missing device instead of silently succeeding', () async {
    await expectLater(engine.setAudioDevice('missing'), throwsArgumentError);
    expect(host.deviceWrites, 0);
    expect(host.device, 'auto');
  });

  test('a silently rejected native write is reported as a failure', () async {
    host.ignoreDeviceWrite = true;
    await expectLater(
      engine.setAudioDevice('wasapi/headphones'),
      throwsStateError,
    );
    expect(host.device, 'auto');
    expect(host.paused, isTrue);
  });

  test(
    'unconfirmed native output pauses playback and rejects success',
    () async {
      host.forcedReadback = 'unknown';
      await expectLater(
        engine.setAudioDevice('wasapi/headphones'),
        throwsStateError,
      );
      expect(host.paused, isTrue);
    },
  );

  test('empty default alias is normalized to the native auto device', () async {
    host.device = 'wasapi/headphones';
    await engine.setAudioDevice('');
    expect(host.device, 'auto');
  });

  test(
    'malformed enumeration is rejected without issuing a device write',
    () async {
      host.countOverride = 1000000;
      await expectLater(engine.listAudioDevices(), throwsStateError);
      await expectLater(engine.setAudioDevice('auto'), throwsStateError);
      expect(host.deviceWrites, 0);
    },
  );

  test(
    'duplicate native identifiers cannot become a device selection',
    () async {
      host.devices.add(const AudioDevice('auto', 'Duplicate'));
      await expectLater(engine.listAudioDevices(), throwsStateError);
      expect(host.deviceWrites, 0);
    },
  );

  test('device writes after disposal are rejected', () async {
    await engine.dispose();
    await expectLater(engine.setAudioDevice('auto'), throwsStateError);
    expect(host.deviceWrites, 0);
  });
}
