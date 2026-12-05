import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tuneberth/app/app_dependencies.dart';
import 'package:tuneberth/app/app_theme.dart';
import 'package:tuneberth/core/storage/app_preferences.dart';
import 'package:tuneberth/features/playback/data/media_kit_playback_engine.dart';
import 'package:tuneberth/features/playback/domain/playback_engine.dart';
import 'package:tuneberth/features/settings/presentation/settings_page.dart';

const _speakerLabel = '扬声器（Realtek(R) Audio）';
const _headphoneLabel = 'USB 耳机 · 高解析度音频设备';

final class _DeviceEngine extends NoopPlaybackEngine {
  final switched = <String>[];
  bool failList = false;
  bool failSwitch = false;
  Completer<void>? listGate;
  Completer<void>? listEntered;
  Completer<void>? switchGate;
  Completer<void>? switchEntered;
  int listCalls = 0;
  String actual = 'auto';

  @override
  Future<List<AudioOutputDeviceInfo>> listAudioDevices() async {
    listCalls++;
    final entered = listEntered;
    if (entered != null && !entered.isCompleted) entered.complete();
    await listGate?.future;
    if (failList) throw StateError('Private native device-list diagnostic');
    return const [
      AudioOutputDeviceInfo(id: 'auto', label: '系统默认输出设备'),
      AudioOutputDeviceInfo(id: 'speakers', label: _speakerLabel),
      AudioOutputDeviceInfo(id: 'headphones', label: _headphoneLabel),
    ];
  }

  @override
  Future<void> setAudioDevice(String deviceId) async {
    switched.add(deviceId);
    final entered = switchEntered;
    if (entered != null && !entered.isCompleted) entered.complete();
    await switchGate?.future;
    if (failSwitch) throw StateError('Private native device-switch diagnostic');
    actual = deviceId;
  }
}

final _selector = find.byWidgetPredicate(
  (widget) =>
      widget is DropdownButtonFormField<String> &&
      widget.decoration.labelText == '输出设备',
);
final _refreshButton = find.byWidgetPredicate(
  (widget) => widget is IconButton && widget.tooltip == '刷新音频设备',
);
final _listError = find.byKey(const ValueKey('audio-devices-error'));
final _listRetry = find.byKey(const ValueKey('audio-devices-retry'));
final _switchError = find.byKey(const ValueKey('audio-device-error'));
final _switchRetry = find.byKey(const ValueKey('audio-device-retry'));

DropdownButtonFormField<String> _dropdown(WidgetTester tester) =>
    tester.widget<DropdownButtonFormField<String>>(_selector);

List<String> _listedIds(WidgetTester tester) => [
  for (final item
      in tester
          .widget<DropdownButton<String>>(
            find.descendant(
              of: _selector,
              matching: find.byType(DropdownButton<String>),
            ),
          )
          .items!)
    item.value!,
];

/// Native-like stream completion can cross the widget-test and real zones.
/// Drain both without waiting for an intentionally pending progress indicator.
Future<void> _drain(WidgetTester tester, Future<void> Function() action) async {
  var done = false;
  Object? failure;
  StackTrace? trace;
  unawaited(
    Future<void>.sync(action).then(
      (_) => done = true,
      onError: (Object error, StackTrace stack) {
        failure = error;
        trace = stack;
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
  expect(done, isTrue, reason: 'Audio-output settings operation did not drain');
  if (failure != null) Error.throwWithStackTrace(failure!, trace!);
}

void _viewport(WidgetTester tester, Size size) {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

Future<void> _scrollToOutput(WidgetTester tester) async {
  await Scrollable.ensureVisible(
    tester.element(find.text('音频输出')),
    alignment: 0.04,
  );
  await tester.pump();
}

Future<void> _choose(WidgetTester tester, String label) async {
  await tester.tap(_selector);
  await tester.pumpAndSettle();
  await tester.tap(find.text(label).last);
  await tester.pump();
}

void main() {
  var captureFontsLoaded = false;

  Future<void> loadCaptureFonts(WidgetTester tester) async {
    if (captureFontsLoaded ||
        Platform.environment['TUNEBERTH_CAPTURE_DIR'] == null) {
      return;
    }
    await tester.runAsync(() async {
      await (FontLoader(
        'MaterialIcons',
      )..addFont(rootBundle.load('fonts/MaterialIcons-Regular.otf'))).load();
      final font = File('C:/Windows/Fonts/msyh.ttc');
      if (await font.exists()) {
        await (FontLoader('Microsoft YaHei')..addFont(
              Future.value(ByteData.sublistView(await font.readAsBytes())),
            ))
            .load();
        captureFontsLoaded = true;
      }
    });
  }

  Widget host(AppDependencies deps, {bool light = false, GlobalKey? boundary}) {
    final base = light ? AppTheme.light : AppTheme.dark;
    return RepaintBoundary(
      key: boundary,
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: captureFontsLoaded
            ? base.copyWith(
                textTheme: base.textTheme.apply(fontFamily: 'Microsoft YaHei'),
              )
            : base,
        localizationsDelegates: GlobalMaterialLocalizations.delegates,
        supportedLocales: const [Locale('zh', 'CN')],
        locale: const Locale('zh', 'CN'),
        home: Scaffold(
          body: SettingsPage(
            themeMode: light ? ThemeMode.light : ThemeMode.dark,
            onThemeModeChanged: (_) {},
            authSession: deps.authSession,
            open115Gateway: deps.open115Gateway,
            libraryController: deps.libraryController,
            playbackCoordinator: deps.playbackCoordinator,
            preferences: deps.preferences,
            crossfade: deps.crossfade,
          ),
        ),
      ),
    );
  }

  Future<AppDependencies> mount(
    WidgetTester tester,
    _DeviceEngine engine, {
    bool light = false,
    GlobalKey? boundary,
  }) async {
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
    await tester.pumpWidget(host(deps, light: light, boundary: boundary));
    await tester.pumpAndSettle();
    await _scrollToOutput(tester);
    await tester.pumpAndSettle();
    return deps;
  }

  Future<void> capture(
    WidgetTester tester,
    GlobalKey boundary,
    String name,
  ) async {
    final destination = Platform.environment['TUNEBERTH_CAPTURE_DIR'];
    if (destination == null) return;
    await tester.pump(const Duration(milliseconds: 80));
    final render =
        boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    await tester.runAsync(() async {
      final image = await render.toImage(pixelRatio: 1);
      try {
        final data = await image.toByteData(format: ui.ImageByteFormat.png);
        final file = File('$destination/audio-output-$name.png');
        await file.parent.create(recursive: true);
        await file.writeAsBytes(data!.buffer.asUint8List());
      } finally {
        image.dispose();
      }
    });
  }

  void expectOutputFits(WidgetTester tester, double width) {
    expect(_selector, findsOneWidget);
    expect(_refreshButton, findsOneWidget);
    for (final finder in [_selector, _refreshButton]) {
      final rect = tester.getRect(finder);
      expect(rect.left, greaterThanOrEqualTo(0));
      expect(rect.right, lessThanOrEqualTo(width));
      expect(rect.top, greaterThanOrEqualTo(0));
      expect(rect.bottom, lessThanOrEqualTo(844));
    }
    expect(tester.takeException(), isNull);
  }

  testWidgets(
    'refresh failure keeps listed devices and offers a list-only retry',
    (tester) async {
      _viewport(tester, const Size(1280, 900));
      final engine = _DeviceEngine();
      final deps = await mount(tester, engine);
      await _choose(tester, _speakerLabel);
      await tester.pumpAndSettle();
      engine.failList = true;
      await tester.tap(_refreshButton);
      await tester.pumpAndSettle();
      expect(find.text('音频输出'), findsOneWidget);
      expect(_listedIds(tester), ['auto', 'speakers', 'headphones']);
      expect(_dropdown(tester).initialValue, 'speakers');
      expect(_listError, findsOneWidget);
      expect(_listRetry, findsOneWidget);
      expect(_switchError, findsNothing);
      expect(_switchRetry, findsNothing);
      expect(find.textContaining('Private native'), findsNothing);
      expect(deps.preferences!.audioOutputDevice, 'speakers');
      engine.failList = false;
      final previousCalls = engine.listCalls;
      await tester.tap(_listRetry);
      await tester.pumpAndSettle();
      expect(engine.listCalls, previousCalls + 1);
      expect(engine.switched, ['speakers']);
      expect(_listError, findsNothing);
      expect(_listRetry, findsNothing);
      expect(_dropdown(tester).onChanged, isNotNull);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('initial listing failure keeps the output section available', (
    tester,
  ) async {
    _viewport(tester, const Size(390, 844));
    final engine = _DeviceEngine()..failList = true;
    final deps = await mount(tester, engine);
    expect(find.text('音频输出'), findsOneWidget);
    expect(find.text('没有可用的输出设备'), findsOneWidget);
    expect(_listedIds(tester), isEmpty);
    expect(_dropdown(tester).onChanged, isNull);
    expect(_listError, findsOneWidget);
    expect(_switchRetry, findsNothing);
    engine.failList = false;
    await tester.tap(_listRetry);
    await tester.pumpAndSettle();
    expect(_listedIds(tester), ['auto', 'speakers', 'headphones']);
    expect(_dropdown(tester).initialValue, 'auto');
    expect(_dropdown(tester).onChanged, isNotNull);
    expect(_listError, findsNothing);
    expect(engine.switched, isEmpty);
    expect(deps.preferences!.audioOutputDevice, '');
    expect(tester.takeException(), isNull);
  });

  testWidgets('refreshing disables selection and both list refresh controls', (
    tester,
  ) async {
    _viewport(tester, const Size(390, 844));
    final engine = _DeviceEngine();
    final deps = await mount(tester, engine);
    engine.failList = true;
    await tester.tap(_refreshButton);
    await tester.pumpAndSettle();
    final gate = Completer<void>();
    final entered = Completer<void>();
    engine
      ..failList = false
      ..listGate = gate
      ..listEntered = entered;
    try {
      final previousCalls = engine.listCalls;
      await tester.tap(_listRetry);
      await _drain(tester, () => entered.future);
      expect(deps.playbackCoordinator.isRefreshingAudioDevices, isTrue);
      expect(_dropdown(tester).onChanged, isNull);
      expect(tester.widget<IconButton>(_refreshButton).onPressed, isNull);
      expect(tester.widget<TextButton>(_listRetry).onPressed, isNull);
      expect(_listedIds(tester), ['auto', 'speakers', 'headphones']);
      expect(_dropdown(tester).initialValue, 'auto');
      expect(
        find.descendant(
          of: _refreshButton,
          matching: find.byType(CircularProgressIndicator),
        ),
        findsOneWidget,
      );
      expect(engine.listCalls, previousCalls + 1);
      gate.complete();
      await tester.pumpAndSettle();
      expect(_listError, findsNothing);
      expect(_dropdown(tester).onChanged, isNotNull);
      expect(tester.widget<IconButton>(_refreshButton).onPressed, isNotNull);
      expect(engine.switched, isEmpty);
      expect(tester.takeException(), isNull);
    } finally {
      if (!gate.isCompleted) gate.complete();
    }
  });

  testWidgets('switching keeps the confirmed selection and disables reentry', (
    tester,
  ) async {
    _viewport(tester, const Size(390, 844));
    final engine = _DeviceEngine();
    final deps = await mount(tester, engine);
    await _choose(tester, _speakerLabel);
    await tester.pumpAndSettle();
    final gate = Completer<void>();
    final entered = Completer<void>();
    engine
      ..switchGate = gate
      ..switchEntered = entered;
    try {
      await _choose(tester, _headphoneLabel);
      await _drain(tester, () => entered.future);
      expect(find.text('正在切换输出设备…'), findsOneWidget);
      expect(_dropdown(tester).initialValue, 'speakers');
      expect(_dropdown(tester).onChanged, isNull);
      expect(tester.widget<IconButton>(_refreshButton).onPressed, isNull);
      expect(deps.playbackCoordinator.selectedAudioDevice, 'speakers');
      expect(deps.preferences!.audioOutputDevice, 'speakers');
      expect(engine.actual, 'speakers');
      gate.complete();
      await tester.pumpAndSettle();
      expect(find.text('正在切换输出设备…'), findsNothing);
      expect(_dropdown(tester).initialValue, 'headphones');
      expect(_dropdown(tester).onChanged, isNotNull);
      expect(tester.widget<IconButton>(_refreshButton).onPressed, isNotNull);
      expect(engine.actual, 'headphones');
      expect(deps.preferences!.audioOutputDevice, 'headphones');
      expect(_switchError, findsNothing);
      expect(tester.takeException(), isNull);
    } finally {
      if (!gate.isCompleted) gate.complete();
    }
  });

  testWidgets(
    'switch failure retains the old selection and retry confirms it',
    (tester) async {
      _viewport(tester, const Size(1280, 900));
      final engine = _DeviceEngine();
      final deps = await mount(tester, engine);
      await _choose(tester, _speakerLabel);
      await tester.pumpAndSettle();
      engine.failSwitch = true;
      await _choose(tester, _headphoneLabel);
      await tester.pumpAndSettle();
      expect(_dropdown(tester).initialValue, 'speakers');
      expect(_switchError, findsOneWidget);
      expect(_switchRetry, findsOneWidget);
      expect(_listRetry, findsNothing);
      expect(find.textContaining('Private native'), findsNothing);
      expect(deps.preferences!.audioOutputDevice, 'speakers');
      engine.failSwitch = false;
      await tester.tap(_switchRetry);
      await tester.pumpAndSettle();
      expect(_dropdown(tester).initialValue, 'headphones');
      expect(engine.actual, 'headphones');
      expect(deps.preferences!.audioOutputDevice, 'headphones');
      expect(_switchError, findsNothing);
      expect(_switchRetry, findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('list retry preserves a separate failed device-switch request', (
    tester,
  ) async {
    _viewport(tester, const Size(390, 844));
    final engine = _DeviceEngine();
    final deps = await mount(tester, engine);
    engine.failSwitch = true;
    await _choose(tester, _headphoneLabel);
    await tester.pumpAndSettle();
    engine.failList = true;
    await tester.tap(_refreshButton);
    await tester.pumpAndSettle();
    expect(_listError, findsOneWidget);
    expect(_switchError, findsOneWidget);
    expect(_listRetry, findsOneWidget);
    expect(_switchRetry, findsOneWidget);
    engine.failList = false;
    await tester.tap(_listRetry);
    await tester.pumpAndSettle();
    expect(_listError, findsNothing);
    expect(_switchError, findsOneWidget);
    expect(engine.switched, ['headphones']);
    expect(deps.preferences!.audioOutputDevice, '');
    engine.failSwitch = false;
    await tester.tap(_switchRetry);
    await tester.pumpAndSettle();
    expect(engine.switched, ['headphones', 'headphones']);
    expect(_dropdown(tester).initialValue, 'headphones');
    expect(_switchError, findsNothing);
    expect(tester.takeException(), isNull);
  });

  for (final width in [390.0, 1280.0]) {
    for (final light in [false, true]) {
      testWidgets(
        'audio output states fit $width ${light ? 'light' : 'dark'}',
        (tester) async {
          _viewport(tester, Size(width, 844));
          await loadCaptureFonts(tester);
          final engine = _DeviceEngine();
          final boundary = GlobalKey();
          final deps = await mount(
            tester,
            engine,
            light: light,
            boundary: boundary,
          );
          final name = '${width.toInt()}-${light ? 'light' : 'dark'}';
          expectOutputFits(tester, width);
          await capture(tester, boundary, '$name-default');
          await _choose(tester, _speakerLabel);
          await tester.pumpAndSettle();

          engine.failList = true;
          await tester.tap(_refreshButton);
          await tester.pumpAndSettle();
          expect(_listError, findsOneWidget);
          expect(_dropdown(tester).initialValue, 'speakers');
          expectOutputFits(tester, width);
          await capture(tester, boundary, '$name-list-error');

          final listGate = Completer<void>();
          final listEntered = Completer<void>();
          engine
            ..failList = false
            ..listGate = listGate
            ..listEntered = listEntered;
          try {
            await tester.tap(_listRetry);
            await _drain(tester, () => listEntered.future);
            expect(_dropdown(tester).onChanged, isNull);
            expectOutputFits(tester, width);
            await capture(tester, boundary, '$name-refreshing');
          } finally {
            listGate.complete();
            engine.listGate = null;
          }
          await tester.pumpAndSettle();

          engine.failSwitch = true;
          await _choose(tester, _headphoneLabel);
          await tester.pumpAndSettle();
          expect(_switchError, findsOneWidget);
          expectOutputFits(tester, width);
          await capture(tester, boundary, '$name-switch-error');

          final switchGate = Completer<void>();
          final switchEntered = Completer<void>();
          engine
            ..failSwitch = false
            ..switchGate = switchGate
            ..switchEntered = switchEntered;
          try {
            await tester.tap(_switchRetry);
            await _drain(tester, () => switchEntered.future);
            expect(find.text('正在切换输出设备…'), findsOneWidget);
            expect(_dropdown(tester).initialValue, 'speakers');
            expectOutputFits(tester, width);
            await capture(tester, boundary, '$name-switching');
          } finally {
            switchGate.complete();
            engine.switchGate = null;
          }
          await tester.pumpAndSettle();
          expect(_dropdown(tester).initialValue, 'headphones');
          expect(deps.preferences!.audioOutputDevice, 'headphones');
          expect(_switchError, findsNothing);
          expectOutputFits(tester, width);
          await capture(tester, boundary, '$name-confirmed');
        },
      );
    }
  }
}
