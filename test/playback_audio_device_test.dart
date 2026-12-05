import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
// Fault injection for the platform acknowledgement of the direct dependency.
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:tuneberth/app/app_dependencies.dart';
import 'package:tuneberth/core/storage/app_preferences.dart';
import 'package:tuneberth/features/playback/data/media_kit_playback_engine.dart';
import 'package:tuneberth/features/playback/domain/playback_engine.dart';

const _deviceKey = 'tuneberth.playback.audio_device';

final class _DeviceEngine extends NoopPlaybackEngine {
  List<AudioOutputDeviceInfo> devices = const [
    AudioOutputDeviceInfo(id: 'auto', label: 'System default'),
    AudioOutputDeviceInfo(id: 'speakers', label: 'Speakers'),
    AudioOutputDeviceInfo(id: 'headphones', label: 'Headphones'),
    AudioOutputDeviceInfo(id: 'hdmi', label: 'HDMI'),
  ];
  final applied = <String>[];
  final events = <String>[];
  Future<void> Function(String)? onDevice;
  Future<void> Function()? onList;
  Completer<void>? volumeGate;
  String actual = 'auto';
  bool disposed = false;
  int concurrent = 0;
  int maxConcurrent = 0;

  void _record(String operation) {
    if (disposed) throw StateError('Native engine already disposed');
    events.add(operation);
  }

  @override
  Future<void> setVolume(double volume) async {
    _record('volume');
    await volumeGate?.future;
  }

  @override
  Future<void> setMuted(bool muted) async => _record('muted');

  @override
  Future<List<AudioOutputDeviceInfo>> listAudioDevices() async {
    _record('list');
    await onList?.call();
    return List.of(devices);
  }

  @override
  Future<void> setAudioDevice(String deviceId) async {
    _record('device:$deviceId');
    applied.add(deviceId);
    concurrent++;
    if (concurrent > maxConcurrent) maxConcurrent = concurrent;
    try {
      await onDevice?.call(deviceId);
      actual = deviceId;
    } finally {
      concurrent--;
    }
  }

  @override
  Future<void> dispose() async {
    events.add('dispose');
    disposed = true;
    await super.dispose();
  }
}

final class _DeviceStore extends InMemorySharedPreferencesStore {
  _DeviceStore() : super.empty();

  final writes = <String>[];
  bool rejectWrites = false;
  bool throwWrites = false;
  bool rejectReads = false;

  @override
  Future<bool> setValue(String valueType, String key, Object value) {
    if (key.endsWith(_deviceKey)) {
      writes.add(value as String);
      if (throwWrites) throw StateError('Platform storage unavailable');
      if (rejectWrites) return Future.value(false);
    }
    return super.setValue(valueType, key, value);
  }

  @override
  Future<Map<String, Object>> getAll() {
    if (rejectReads) throw StateError('Platform storage unavailable');
    return super.getAll();
  }
}

Future<({AppDependencies deps, AppPreferences prefs, _DeviceEngine engine})>
_fixture({_DeviceEngine? engine, AppPreferences? prefs}) async {
  final preferences = prefs ?? await AppPreferences.load();
  final playbackEngine = engine ?? _DeviceEngine();
  final deps = AppDependencies.createInMemory(
    playbackEngine: playbackEngine,
    preferences: preferences,
  );
  addTearDown(deps.dispose);
  await Future<void>.delayed(Duration.zero);
  return (deps: deps, prefs: preferences, engine: playbackEngine);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('preferences tolerate mistyped data and restore trimmed IDs', () async {
    final prefs = await AppPreferences.load();
    final raw = await SharedPreferences.getInstance();
    expect(prefs.audioOutputDevice, '');
    await raw.setInt(_deviceKey, 7);
    expect(prefs.audioOutputDevice, '');
    await raw.setBool(_deviceKey, true);
    expect(prefs.audioOutputDevice, '');
    await raw.setString(_deviceKey, '  speakers  ');
    expect(prefs.audioOutputDevice, 'speakers');
    await prefs.setAudioOutputDevice('headphones');
    await raw.reload();
    expect(
      AppPreferences.fromSharedPreferences(raw).audioOutputDevice,
      'headphones',
    );
  });

  test('selection and storage wait for native acknowledgement', () async {
    final f = await _fixture();
    final coordinator = f.deps.playbackCoordinator;
    final entered = Completer<void>();
    final release = Completer<void>();
    f.engine.onDevice = (_) async {
      entered.complete();
      await release.future;
    };
    var notifications = 0;
    coordinator.addListener(() => notifications++);
    final setting = coordinator.setAudioDevice('speakers');
    try {
      await entered.future;
      expect(coordinator.isUpdatingAudioDevice, isTrue);
      expect(coordinator.selectedAudioDevice, '');
      expect(f.prefs.audioOutputDevice, '');
      expect(f.engine.actual, 'auto');
      expect(notifications, greaterThan(0));
    } finally {
      release.complete();
    }
    await setting;
    expect(coordinator.isUpdatingAudioDevice, isFalse);
    expect(coordinator.selectedAudioDevice, 'speakers');
    expect(f.prefs.audioOutputDevice, 'speakers');
    expect(coordinator.audioDeviceError, isNull);
  });

  test('native failure retains the old selection and supports retry', () async {
    final f = await _fixture();
    final coordinator = f.deps.playbackCoordinator;
    await coordinator.setAudioDevice('speakers');
    f.engine.onDevice = (_) async =>
        throw StateError('native-sensitive-diagnostic');
    await expectLater(
      coordinator.setAudioDevice('headphones'),
      throwsStateError,
    );
    expect(coordinator.selectedAudioDevice, 'speakers');
    expect(f.engine.actual, 'speakers');
    expect(f.prefs.audioOutputDevice, 'speakers');
    expect(coordinator.isUpdatingAudioDevice, isFalse);
    expect(coordinator.audioDeviceError, contains('未能切换'));
    expect(
      coordinator.audioDeviceError,
      isNot(contains('native-sensitive-diagnostic')),
    );
    f.engine.onDevice = null;
    await coordinator.retryAudioDevice();
    expect(coordinator.selectedAudioDevice, 'headphones');
    expect(f.prefs.audioOutputDevice, 'headphones');
    expect(coordinator.audioDeviceError, isNull);
  });

  test('unavailable IDs are rejected before a native mutation', () async {
    final f = await _fixture();
    final coordinator = f.deps.playbackCoordinator;
    await coordinator.setAudioDevice('speakers');
    await expectLater(coordinator.setAudioDevice('missing'), throwsStateError);
    expect(f.engine.applied, ['speakers']);
    expect(coordinator.selectedAudioDevice, 'speakers');
    expect(f.prefs.audioOutputDevice, 'speakers');
    f.engine.devices = [
      ...f.engine.devices,
      const AudioOutputDeviceInfo(id: 'missing', label: 'Reconnected'),
    ];
    await coordinator.retryAudioDevice();
    expect(f.engine.applied, ['speakers', 'missing']);
    expect(f.prefs.audioOutputDevice, 'missing');
  });

  test('listing failure preserves selection and remains retryable', () async {
    final f = await _fixture();
    final coordinator = f.deps.playbackCoordinator;
    await coordinator.setAudioDevice('speakers');
    f.engine.onList = () async => throw StateError('Device list unavailable');
    await expectLater(
      coordinator.setAudioDevice('headphones'),
      throwsStateError,
    );
    expect(f.engine.applied, ['speakers']);
    expect(coordinator.selectedAudioDevice, 'speakers');
    expect(f.prefs.audioOutputDevice, 'speakers');
    f.engine.onList = null;
    await coordinator.retryAudioDevice();
    expect(f.prefs.audioOutputDevice, 'headphones');
  });

  test(
    'startup listing failure is explained without creating a switch intent',
    () async {
      final engine = _DeviceEngine();
      engine.onList = () async =>
          throw StateError('native-sensitive-list-diagnostic');
      final f = await _fixture(engine: engine);
      final coordinator = f.deps.playbackCoordinator;
      expect(coordinator.audioDevices, isEmpty);
      expect(coordinator.audioDevicesError, contains('重试刷新'));
      expect(
        coordinator.audioDevicesError,
        isNot(contains('native-sensitive-list-diagnostic')),
      );
      expect(coordinator.audioDeviceError, isNull);
      expect(coordinator.isRefreshingAudioDevices, isFalse);
      await coordinator.retryAudioDevice();
      expect(engine.applied, isEmpty);
      engine.onList = null;
      await coordinator.refreshAudioDevices();
      expect(coordinator.audioDevices, hasLength(4));
      expect(coordinator.audioDevicesError, isNull);
      expect(engine.applied, isEmpty);
      expect(f.prefs.audioOutputDevice, '');
    },
  );

  test(
    'failed refresh retains the list and confirmed device for retry',
    () async {
      final f = await _fixture();
      final coordinator = f.deps.playbackCoordinator;
      await coordinator.setAudioDevice('speakers');
      final previousIds = coordinator.audioDevices
          .map((device) => device.id)
          .toList();
      f.engine.onList = () async => throw StateError('Listing failed');
      await coordinator.refreshAudioDevices();
      expect(coordinator.audioDevices.map((device) => device.id), previousIds);
      expect(coordinator.selectedAudioDevice, 'speakers');
      expect(f.prefs.audioOutputDevice, 'speakers');
      expect(coordinator.audioDevicesError, isNotNull);
      expect(coordinator.audioDeviceError, isNull);
      f.engine.onList = null;
      await coordinator.refreshAudioDevices();
      expect(coordinator.audioDevicesError, isNull);
      expect(f.engine.applied, ['speakers']);
    },
  );

  test(
    'empty refresh remains visible and a later device list recovers',
    () async {
      final f = await _fixture();
      final coordinator = f.deps.playbackCoordinator;
      f.engine.devices = const [];
      await coordinator.refreshAudioDevices();
      expect(coordinator.audioDevices, hasLength(4));
      expect(coordinator.audioDevicesError, contains('未检测到'));
      expect(coordinator.audioDeviceError, isNull);
      f.engine.devices = const [
        AudioOutputDeviceInfo(id: 'auto', label: 'System default'),
      ];
      await coordinator.refreshAudioDevices();
      expect(coordinator.audioDevices, hasLength(1));
      expect(coordinator.audioDevicesError, isNull);
    },
  );

  test(
    'refresh merges concurrent requests and keeps switch failures separate',
    () async {
      final f = await _fixture();
      final coordinator = f.deps.playbackCoordinator;
      f.engine.onDevice = (_) async => throw StateError('Switch failed');
      await expectLater(
        coordinator.setAudioDevice('speakers'),
        throwsStateError,
      );
      final switchError = coordinator.audioDeviceError;
      final entered = Completer<void>();
      final release = Completer<void>();
      var reads = 0;
      f.engine.onList = () async {
        reads++;
        entered.complete();
        await release.future;
      };
      final first = coordinator.refreshAudioDevices();
      try {
        await entered.future;
        final second = coordinator.refreshAudioDevices();
        expect(identical(first, second), isTrue);
        expect(coordinator.isRefreshingAudioDevices, isTrue);
        release.complete();
        await Future.wait([first, second]);
        expect(reads, 1);
        expect(coordinator.isRefreshingAudioDevices, isFalse);
        expect(coordinator.audioDevicesError, isNull);
        expect(coordinator.audioDeviceError, switchError);
        expect(f.engine.applied, ['speakers']);
      } finally {
        if (!release.isCompleted) release.complete();
      }
    },
  );

  test(
    'close drains an in-flight device refresh before native disposal',
    () async {
      final f = await _fixture();
      final coordinator = f.deps.playbackCoordinator;
      final entered = Completer<void>();
      final release = Completer<void>();
      f.engine.onList = () async {
        entered.complete();
        await release.future;
      };
      final refresh = coordinator.refreshAudioDevices();
      try {
        await entered.future;
        var closed = false;
        final closing = f.deps.dispose().then((_) => closed = true);
        await Future<void>.delayed(Duration.zero);
        expect(closed, isFalse);
        expect(f.engine.disposed, isFalse);
        release.complete();
        await refresh;
        await closing;
        expect(f.engine.disposed, isTrue);
        final calls = f.engine.events.length;
        await coordinator.refreshAudioDevices();
        expect(f.engine.events, hasLength(calls));
      } finally {
        if (!release.isCompleted) release.complete();
      }
    },
  );

  for (final throwWrites in [false, true]) {
    test('native success with ${throwWrites ? 'throwing' : 'rejected'} storage '
        'keeps the actual device and the old durable value', () async {
      final store = _DeviceStore();
      SharedPreferencesStorePlatform.instance = store;
      final f = await _fixture();
      final coordinator = f.deps.playbackCoordinator;
      await coordinator.setAudioDevice('speakers');
      store
        ..rejectWrites = !throwWrites
        ..throwWrites = throwWrites;
      await expectLater(
        coordinator.setAudioDevice('headphones'),
        throwsStateError,
      );
      expect(f.engine.actual, 'headphones');
      expect(coordinator.selectedAudioDevice, 'headphones');
      expect(coordinator.audioDeviceError, contains('已切换'));
      expect(coordinator.audioDeviceError, contains('未能保存'));
      expect(f.prefs.audioOutputDevice, 'speakers');
      expect(coordinator.isUpdatingAudioDevice, isFalse);
      store
        ..rejectWrites = false
        ..throwWrites = false;
      await coordinator.retryAudioDevice();
      expect(f.prefs.audioOutputDevice, 'headphones');
      expect(coordinator.audioDeviceError, isNull);
    });
  }

  test(
    'a failed reload cannot expose an unacknowledged cached value',
    () async {
      final store = _DeviceStore();
      SharedPreferencesStorePlatform.instance = store;
      final f = await _fixture();
      final coordinator = f.deps.playbackCoordinator;
      await coordinator.setAudioDevice('speakers');
      store
        ..rejectWrites = true
        ..rejectReads = true;
      await expectLater(
        coordinator.setAudioDevice('headphones'),
        throwsStateError,
      );
      expect(coordinator.selectedAudioDevice, 'headphones');
      expect(f.prefs.audioOutputDevice, 'speakers');
      store
        ..rejectWrites = false
        ..rejectReads = false;
      await coordinator.retryAudioDevice();
      expect(f.prefs.audioOutputDevice, 'headphones');
    },
  );

  test('rapid choices serialize and persist only the latest request', () async {
    final store = _DeviceStore();
    SharedPreferencesStorePlatform.instance = store;
    final f = await _fixture();
    final coordinator = f.deps.playbackCoordinator;
    final firstEntered = Completer<void>();
    final firstRelease = Completer<void>();
    final lastEntered = Completer<void>();
    final lastRelease = Completer<void>();
    f.engine.onDevice = (id) async {
      if (id == 'speakers') {
        firstEntered.complete();
        await firstRelease.future;
      } else if (id == 'hdmi') {
        lastEntered.complete();
        await lastRelease.future;
      }
    };
    final first = coordinator.setAudioDevice('speakers');
    try {
      await firstEntered.future;
      final second = coordinator.setAudioDevice('headphones');
      final last = coordinator.setAudioDevice('hdmi');
      expect(identical(first, second), isTrue);
      expect(identical(first, last), isTrue);
      expect(coordinator.selectedAudioDevice, '');
      firstRelease.complete();
      await lastEntered.future;
      expect(coordinator.selectedAudioDevice, 'speakers');
      expect(f.prefs.audioOutputDevice, '');
      expect(store.writes, isEmpty);
      expect(coordinator.isUpdatingAudioDevice, isTrue);
      lastRelease.complete();
      await Future.wait([first, second, last]);
      expect(f.engine.applied, ['speakers', 'hdmi']);
      expect(f.engine.maxConcurrent, 1);
      expect(store.writes, ['hdmi']);
      expect(coordinator.selectedAudioDevice, 'hdmi');
      expect(f.prefs.audioOutputDevice, 'hdmi');
      expect(coordinator.audioDeviceError, isNull);
    } finally {
      if (!firstRelease.isCompleted) firstRelease.complete();
      if (!lastRelease.isCompleted) lastRelease.complete();
      await first;
    }
  });

  test(
    'a successful queued request clears an earlier native failure',
    () async {
      final f = await _fixture();
      final coordinator = f.deps.playbackCoordinator;
      final entered = Completer<void>();
      final release = Completer<void>();
      f.engine.onDevice = (id) async {
        if (id != 'speakers') return;
        entered.complete();
        await release.future;
        throw StateError('Native speakers unavailable');
      };
      final first = coordinator.setAudioDevice('speakers');
      try {
        await entered.future;
        final last = coordinator.setAudioDevice('headphones');
        release.complete();
        await Future.wait([first, last]);
        expect(f.engine.applied, ['speakers', 'headphones']);
        expect(f.engine.maxConcurrent, 1);
        expect(coordinator.selectedAudioDevice, 'headphones');
        expect(f.prefs.audioOutputDevice, 'headphones');
        expect(coordinator.audioDeviceError, isNull);
      } finally {
        if (!release.isCompleted) release.complete();
        await first;
      }
    },
  );

  test(
    'blank default uses native auto and preserves explicit legacy IDs',
    () async {
      final f = await _fixture();
      final coordinator = f.deps.playbackCoordinator;
      await coordinator.setAudioDevice('speakers');
      await coordinator.setAudioDevice('  ');
      expect(f.engine.actual, 'auto');
      expect(coordinator.selectedAudioDevice, 'auto');
      expect(f.prefs.audioOutputDevice, 'auto');
      f.engine.devices = const [
        AudioOutputDeviceInfo(id: '', label: 'Legacy system default'),
      ];
      await coordinator.setAudioDevice('');
      expect(f.engine.actual, '');
      expect(coordinator.selectedAudioDevice, '');
      expect(f.prefs.audioOutputDevice, '');
    },
  );

  test('startup saved device is an intent until native confirmation', () async {
    final prefs = await AppPreferences.load();
    await prefs.setAudioOutputDevice('speakers');
    final engine = _DeviceEngine();
    final entered = Completer<void>();
    final release = Completer<void>();
    engine.onDevice = (_) async {
      entered.complete();
      await release.future;
    };
    final f = await _fixture(engine: engine, prefs: prefs);
    try {
      await entered.future;
      expect(f.deps.playbackCoordinator.selectedAudioDevice, '');
      expect(f.deps.playbackCoordinator.isUpdatingAudioDevice, isTrue);
      expect(engine.actual, 'auto');
      release.complete();
      await Future<void>.delayed(Duration.zero);
      expect(f.deps.playbackCoordinator.selectedAudioDevice, 'speakers');
      expect(f.deps.playbackCoordinator.isUpdatingAudioDevice, isFalse);
      expect(engine.applied, ['speakers']);
    } finally {
      if (!release.isCompleted) release.complete();
    }
  });

  test(
    'unavailable startup preference stays unconfirmed and retryable',
    () async {
      final prefs = await AppPreferences.load();
      await prefs.setAudioOutputDevice('unplugged');
      final f = await _fixture(prefs: prefs);
      final coordinator = f.deps.playbackCoordinator;
      expect(coordinator.selectedAudioDevice, '');
      expect(coordinator.audioDeviceError, isNotNull);
      expect(f.engine.applied, isEmpty);
      expect(prefs.audioOutputDevice, 'unplugged');
      f.engine.devices = [
        ...f.engine.devices,
        const AudioOutputDeviceInfo(id: 'unplugged', label: 'Reconnected'),
      ];
      await coordinator.retryAudioDevice();
      expect(coordinator.selectedAudioDevice, 'unplugged');
      expect(coordinator.audioDeviceError, isNull);
    },
  );

  test('manual choice supersedes restoration waiting behind volume', () async {
    final prefs = await AppPreferences.load();
    await prefs.setAudioOutputDevice('speakers');
    final volume = Completer<void>();
    final engine = _DeviceEngine()..volumeGate = volume;
    final f = await _fixture(engine: engine, prefs: prefs);
    try {
      await f.deps.playbackCoordinator.setAudioDevice('headphones');
      volume.complete();
      await Future<void>.delayed(Duration.zero);
      expect(engine.applied, ['headphones']);
      expect(f.deps.playbackCoordinator.selectedAudioDevice, 'headphones');
      expect(prefs.audioOutputDevice, 'headphones');
    } finally {
      if (!volume.isCompleted) volume.complete();
    }
  });

  test(
    'manual choice queues behind a restore already applying natively',
    () async {
      final prefs = await AppPreferences.load();
      await prefs.setAudioOutputDevice('speakers');
      final entered = Completer<void>();
      final release = Completer<void>();
      final engine = _DeviceEngine();
      engine.onDevice = (id) async {
        if (id != 'speakers') return;
        entered.complete();
        await release.future;
      };
      final f = await _fixture(engine: engine, prefs: prefs);
      try {
        await entered.future;
        final manual = f.deps.playbackCoordinator.setAudioDevice('headphones');
        release.complete();
        await manual;
        expect(engine.applied, ['speakers', 'headphones']);
        expect(engine.maxConcurrent, 1);
        expect(f.deps.playbackCoordinator.selectedAudioDevice, 'headphones');
        expect(prefs.audioOutputDevice, 'headphones');
      } finally {
        if (!release.isCompleted) release.complete();
      }
    },
  );

  test('close waits for the accepted native operation and storage', () async {
    final f = await _fixture();
    final entered = Completer<void>();
    final release = Completer<void>();
    f.engine.onDevice = (_) async {
      entered.complete();
      await release.future;
    };
    final setting = f.deps.playbackCoordinator.setAudioDevice('speakers');
    try {
      await entered.future;
      var closed = false;
      final closing = f.deps.dispose().then((_) => closed = true);
      await Future<void>.delayed(Duration.zero);
      expect(closed, isFalse);
      expect(f.engine.disposed, isFalse);
      release.complete();
      await setting;
      await closing;
      expect(f.engine.disposed, isTrue);
      expect(f.engine.actual, 'speakers');
      expect(f.prefs.audioOutputDevice, 'speakers');
      expect(f.engine.events.last, 'dispose');
      await expectLater(
        f.deps.playbackCoordinator.setAudioDevice('headphones'),
        throwsStateError,
      );
    } finally {
      if (!release.isCompleted) release.complete();
    }
  });

  test('close during device validation prevents a native switch', () async {
    final f = await _fixture();
    final entered = Completer<void>();
    final release = Completer<void>();
    f.engine.onList = () async {
      entered.complete();
      await release.future;
    };
    final coordinator = f.deps.playbackCoordinator;
    final setting = coordinator.setAudioDevice('speakers');
    final outcome = expectLater(setting, throwsStateError);
    try {
      await entered.future;
      var closed = false;
      final closing = coordinator.close().then((_) => closed = true);
      await Future<void>.delayed(Duration.zero);
      expect(closed, isFalse);
      release.complete();
      await outcome;
      await closing;
      expect(f.engine.applied, isEmpty);
      expect(coordinator.selectedAudioDevice, '');
      expect(f.prefs.audioOutputDevice, '');
    } finally {
      if (!release.isCompleted) release.complete();
    }
  });

  test(
    'close cancels queued work and retains the last accepted device',
    () async {
      final f = await _fixture();
      final entered = Completer<void>();
      final release = Completer<void>();
      f.engine.onDevice = (_) async {
        entered.complete();
        await release.future;
      };
      final coordinator = f.deps.playbackCoordinator;
      final setting = coordinator.setAudioDevice('speakers');
      final outcome = expectLater(setting, throwsStateError);
      try {
        await entered.future;
        final queued = coordinator.setAudioDevice('headphones');
        expect(identical(setting, queued), isTrue);
        final closing = coordinator.close();
        release.complete();
        await outcome;
        await closing;
        expect(f.engine.applied, ['speakers']);
        expect(f.engine.actual, 'speakers');
        expect(coordinator.selectedAudioDevice, 'speakers');
        expect(f.prefs.audioOutputDevice, 'speakers');
        expect(coordinator.isUpdatingAudioDevice, isFalse);
      } finally {
        if (!release.isCompleted) release.complete();
      }
    },
  );

  test(
    'close drains initialization and suppresses delayed restoration',
    () async {
      final prefs = await AppPreferences.load();
      await prefs.setAudioOutputDevice('speakers');
      final volume = Completer<void>();
      final engine = _DeviceEngine()..volumeGate = volume;
      final f = await _fixture(engine: engine, prefs: prefs);
      try {
        var closed = false;
        final closing = f.deps.dispose().then((_) => closed = true);
        await Future<void>.delayed(Duration.zero);
        expect(closed, isFalse);
        expect(engine.disposed, isFalse);
        volume.complete();
        await closing;
        expect(engine.applied, isEmpty);
        expect(engine.events, ['volume', 'dispose']);
        expect(prefs.audioOutputDevice, 'speakers');
        expect(f.deps.playbackCoordinator.selectedAudioDevice, '');
      } finally {
        if (!volume.isCompleted) volume.complete();
      }
    },
  );

  test('close waits for an already-started startup device restore', () async {
    final prefs = await AppPreferences.load();
    await prefs.setAudioOutputDevice('speakers');
    final entered = Completer<void>();
    final release = Completer<void>();
    final engine = _DeviceEngine();
    engine.onDevice = (_) async {
      entered.complete();
      await release.future;
    };
    final f = await _fixture(engine: engine, prefs: prefs);
    try {
      await entered.future;
      var closed = false;
      final closing = f.deps.dispose().then((_) => closed = true);
      await Future<void>.delayed(Duration.zero);
      expect(closed, isFalse);
      expect(engine.disposed, isFalse);
      release.complete();
      await closing;
      expect(engine.applied, ['speakers']);
      expect(engine.actual, 'speakers');
      expect(engine.events, [
        'volume',
        'muted',
        'list',
        'device:speakers',
        'dispose',
      ]);
      expect(prefs.audioOutputDevice, 'speakers');
    } finally {
      if (!release.isCompleted) release.complete();
    }
  });
}
