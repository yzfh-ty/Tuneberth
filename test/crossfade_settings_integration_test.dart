import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tuneberth/app/app.dart';
import 'package:tuneberth/app/app_dependencies.dart';
import 'package:tuneberth/core/storage/app_preferences.dart';
import 'package:tuneberth/features/playback/data/media_kit_playback_engine.dart';
import 'package:tuneberth/features/playback/domain/crossfade_control.dart';
import 'package:tuneberth/features/playback/domain/playback_engine.dart';

class _Engine extends NoopPlaybackEngine implements CrossfadeControl {
  @override
  CrossfadeSettings crossfadeSettings = const CrossfadeSettings();
  @override
  CrossfadeCapability get crossfadeCapability =>
      const CrossfadeCapability(available: true);
  @override
  Duration get successorPreparationLeadTime => const Duration(seconds: 5);
  @override
  Stream<OutgoingPlaybackEnded> get outgoingPlaybackEnded =>
      const Stream.empty();
  @override
  Future<void> finishOutgoingPlayback() async {}
  @override
  Future<void> setCrossfadeSettings(CrossfadeSettings settings) async {
    crossfadeSettings = settings;
  }
}

class _DeviceEngine extends NoopPlaybackEngine {
  bool failDevice = false;
  Completer<void>? deviceGate;
  String device = '';
  @override
  Future<List<AudioOutputDeviceInfo>> listAudioDevices() async => const [
    AudioOutputDeviceInfo(id: '', label: '系统默认'),
    AudioOutputDeviceInfo(id: 'headphones', label: '测试耳机'),
  ];
  @override
  Future<void> setAudioDevice(String id) async {
    await deviceGate?.future;
    if (failDevice) throw StateError('Device rejected');
    device = id;
  }
}

Future<void> _drain(WidgetTester tester, Future<void> Function() action) async {
  var done = false;
  Object? error;
  StackTrace? stack;
  unawaited(
    Future<void>.sync(action).then(
      (_) => done = true,
      onError: (Object failure, StackTrace trace) {
        error = failure;
        stack = trace;
        done = true;
      },
    ),
  );
  for (var attempt = 0; attempt < 300 && !done; attempt++) {
    await tester.pump(const Duration(milliseconds: 16));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 1)),
    );
  }
  expect(done, isTrue, reason: 'App settings operation did not drain');
  if (error != null) Error.throwWithStackTrace(error!, stack!);
}

void main() {
  final deviceSelector = find.byWidgetPredicate(
    (widget) =>
        widget is DropdownButtonFormField<String> &&
        widget.decoration.labelText == '输出设备',
  );

  Future<AppDependencies> mountDeviceSettings(
    WidgetTester tester,
    _DeviceEngine engine,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1280, 900);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    SharedPreferences.setMockInitialValues({});
    final preferences = (await tester.runAsync(AppPreferences.load))!;
    final deps = AppDependencies.createInMemory(
      playbackEngine: engine,
      preferences: preferences,
    );
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      await _drain(tester, deps.dispose);
    });
    await tester.pumpWidget(TuneberthApp(dependencies: deps));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('navigation-settings')));
    await tester.pumpAndSettle();
    await tester.ensureVisible(deviceSelector);
    await tester.pumpAndSettle();
    return deps;
  }

  Future<void> chooseDevice(WidgetTester tester) async {
    await tester.tap(deviceSelector);
    await tester.pumpAndSettle();
    await tester.tap(find.text('测试耳机').last);
    await tester.pump();
  }

  testWidgets(
    'device failure keeps confirmed selection and offers a working retry',
    (tester) async {
      final engine = _DeviceEngine();
      final deps = await mountDeviceSettings(tester, engine);
      engine.failDevice = true;
      await chooseDevice(tester);
      await tester.pumpAndSettle();
      expect(deps.playbackCoordinator.selectedAudioDevice, '');
      expect(deps.preferences!.audioOutputDevice, '');
      expect(
        tester
            .widget<DropdownButtonFormField<String>>(deviceSelector)
            .initialValue,
        '',
      );
      expect(find.byKey(const ValueKey('audio-device-error')), findsOneWidget);
      expect(tester.takeException(), isNull);
      engine.failDevice = false;
      await tester.tap(find.byKey(const ValueKey('audio-device-retry')));
      await tester.pumpAndSettle();
      expect(engine.device, 'headphones');
      expect(deps.playbackCoordinator.selectedAudioDevice, 'headphones');
      expect(deps.preferences!.audioOutputDevice, 'headphones');
      expect(find.byKey(const ValueKey('audio-device-error')), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'pending device change disables selection until native confirmation',
    (tester) async {
      final engine = _DeviceEngine();
      final deps = await mountDeviceSettings(tester, engine);
      final gate = Completer<void>();
      engine.deviceGate = gate;
      try {
        await chooseDevice(tester);
        expect(find.text('正在切换输出设备…'), findsOneWidget);
        final selector = tester.widget<DropdownButtonFormField<String>>(
          deviceSelector,
        );
        expect(selector.onChanged, isNull);
        expect(selector.initialValue, '');
        expect(deps.playbackCoordinator.selectedAudioDevice, '');
      } finally {
        gate.complete();
      }
      await tester.pumpAndSettle();
      expect(engine.device, 'headphones');
      expect(deps.playbackCoordinator.selectedAudioDevice, 'headphones');
      expect(find.text('正在切换输出设备…'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'settings navigation configures injected engine and retains applied duration',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1280, 900);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      SharedPreferences.setMockInitialValues({});
      final preferences = (await tester.runAsync(AppPreferences.load))!;
      final engine = _Engine();
      final deps = AppDependencies.createInMemory(
        playbackEngine: engine,
        preferences: preferences,
      );
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await _drain(tester, deps.dispose);
      });
      await _drain(tester, deps.crossfade!.initialize);
      await tester.pumpWidget(TuneberthApp(dependencies: deps));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('navigation-settings')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(
        find.byKey(const ValueKey('crossfade-enabled')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('crossfade-enabled')));
      await tester.pumpAndSettle();
      final duration = find.byType(DropdownButtonFormField<Duration>);
      await tester.ensureVisible(duration);
      await tester.pumpAndSettle();
      await tester.tap(duration);
      await tester.pumpAndSettle();
      await tester.tap(find.text('6 秒').last);
      await tester.pumpAndSettle();
      expect(
        engine.crossfadeSettings,
        const CrossfadeSettings(enabled: true, duration: Duration(seconds: 6)),
      );
      expect(preferences.crossfade, engine.crossfadeSettings);
      await tester.tap(find.byKey(const ValueKey('navigation-library')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('navigation-settings')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(duration);
      await tester.pumpAndSettle();
      expect(
        tester.widget<DropdownButtonFormField<Duration>>(duration).initialValue,
        const Duration(seconds: 6),
      );
      expect(tester.takeException(), isNull);
    },
  );
}
