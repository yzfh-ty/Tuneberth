import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/app/app_theme.dart';
import 'package:tuneberth/features/playback/domain/equalizer_settings.dart';
import 'package:tuneberth/features/playback/presentation/equalizer_controller.dart';
import 'package:tuneberth/features/playback/presentation/equalizer_panel.dart';

class _Backend implements AudioEqualizerBackend {
  final applied = <EqualizerSettings>[];
  Future<void> Function(EqualizerSettings)? onApply;

  @override
  Future<void> apply(EqualizerSettings settings) async {
    await onApply?.call(settings);
    applied.add(settings);
  }
}

Future<void> _drainAction(
  WidgetTester tester,
  Future<void> Function() action,
) async {
  var done = false;
  Object? failure;
  StackTrace? trace;
  unawaited(
    Future.sync(action).then(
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
  }
  expect(done, isTrue, reason: 'equalizer action did not finish');
  if (failure != null) Error.throwWithStackTrace(failure!, trace!);
  await tester.pump();
}

void main() {
  var captureFontLoaded = false;

  Future<void> loadCaptureFonts(WidgetTester tester) async {
    if (captureFontLoaded ||
        Platform.environment['TUNEBERTH_CAPTURE_DIR'] == null) {
      return;
    }
    await tester.runAsync(() async {
      final icons = FontLoader('MaterialIcons')
        ..addFont(rootBundle.load('fonts/MaterialIcons-Regular.otf'));
      await icons.load();
      final font = File('C:/Windows/Fonts/msyh.ttc');
      if (await font.exists()) {
        final loader = FontLoader('Microsoft YaHei')
          ..addFont(
            Future.value(ByteData.sublistView(await font.readAsBytes())),
          );
        await loader.load();
        captureFontLoaded = true;
      }
    });
  }

  Widget host(
    EqualizerController? controller, {
    bool light = false,
    GlobalKey? boundary,
  }) {
    final baseTheme = light ? AppTheme.light : AppTheme.dark;
    final theme = captureFontLoaded
        ? baseTheme.copyWith(
            textTheme: baseTheme.textTheme.apply(fontFamily: 'Microsoft YaHei'),
          )
        : baseTheme;
    return RepaintBoundary(
      key: boundary,
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: theme,
        localizationsDelegates: GlobalMaterialLocalizations.delegates,
        supportedLocales: const [Locale('zh', 'CN')],
        locale: const Locale('zh', 'CN'),
        home: Scaffold(
          body: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(24, 8, 24, 32),
            child: Align(
              alignment: Alignment.topLeft,
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 720),
                child: EqualizerPanel(controller: controller),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Future<void> pumpPanel(
    WidgetTester tester,
    EqualizerController controller,
  ) async {
    await _drainAction(tester, controller.initialize);
    await tester.pumpWidget(host(controller));
    await tester.pumpAndSettle();
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      await _drainAction(tester, controller.close);
    });
  }

  Future<void> selectPreset(WidgetTester tester, String label) async {
    await tester.tap(find.byType(DropdownButtonFormField<String>));
    await tester.pumpAndSettle();
    await tester.tap(find.text(label).last);
    await tester.pumpAndSettle();
  }

  Future<void> capture(
    WidgetTester tester,
    GlobalKey boundary,
    String name,
  ) async {
    final destination = Platform.environment['TUNEBERTH_CAPTURE_DIR'];
    if (destination == null) return;
    await tester.pump(const Duration(milliseconds: 200));
    final render =
        boundary.currentContext!.findRenderObject() as RenderRepaintBoundary;
    await tester.runAsync(() async {
      final image = await render.toImage(pixelRatio: 1);
      try {
        final data = await image.toByteData(format: ui.ImageByteFormat.png);
        await Directory(destination).create(recursive: true);
        await File('$destination/equalizer-$name.png')
            .writeAsBytes(data!.buffer.asUint8List());
      } finally {
        image.dispose();
      }
    });
  }

  testWidgets('switch enables editing and disabling preserves the curve', (
    tester,
  ) async {
    final backend = _Backend();
    final saved = <EqualizerSettings>[];
    final controller = EqualizerController(
      backend: backend,
      initialSettings: EqualizerSettings().applyPreset(EqualizerPreset.vocal),
      saveSettings: (settings) async => saved.add(settings),
    );
    await pumpPanel(tester, controller);
    expect(
      tester
          .widget<Slider>(find.byKey(const ValueKey('equalizer-band-0')))
          .onChanged,
      isNull,
    );
    await tester.tap(find.byKey(const ValueKey('equalizer-enabled')));
    await tester.pumpAndSettle();
    expect(controller.settings.enabled, isTrue);
    expect(controller.settings.preset, EqualizerPreset.vocal);
    expect(
      tester
          .widget<Slider>(find.byKey(const ValueKey('equalizer-band-0')))
          .onChanged,
      isNotNull,
    );
    await tester.tap(find.byKey(const ValueKey('equalizer-enabled')));
    await tester.pumpAndSettle();
    expect(controller.settings.enabled, isFalse);
    expect(controller.settings.preset, EqualizerPreset.vocal);
    expect(saved.map((settings) => settings.enabled), [true, false]);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'preset saves and restores its curve with conservative headroom',
    (tester) async {
      String? stored;
      final controller = EqualizerController(
        backend: _Backend(),
        initialSettings: EqualizerSettings(enabled: true),
        saveSettings: (settings) async => stored = settings.encode(),
      );
      await pumpPanel(tester, controller);
      await selectPreset(tester, '低音增强');
      expect(controller.settings.preset, EqualizerPreset.bassBoost);
      expect(find.text('自动预留 12 dB 余量 · 前级合计 -12 dB'), findsOneWidget);
      expect(
        tester
            .widget<Text>(find.byKey(const ValueKey('equalizer-band-value-0')))
            .data,
        '+4 dB',
      );
      final restored = EqualizerController(
        backend: _Backend(),
        initialSettings: EqualizerSettings.tryDecode(stored),
      );
      await _drainAction(tester, restored.initialize);
      expect(restored.settings, controller.settings);
      await _drainAction(tester, restored.close);
    },
  );

  testWidgets('band dragging stays local until release and derives custom', (
    tester,
  ) async {
    final backend = _Backend();
    final saved = <EqualizerSettings>[];
    final controller = EqualizerController(
      backend: backend,
      initialSettings: EqualizerSettings(enabled: true),
      saveSettings: (settings) async => saved.add(settings),
    );
    await pumpPanel(tester, controller);
    final slider = find.byKey(const ValueKey('equalizer-band-0'));
    final gesture = await tester.startGesture(tester.getCenter(slider));
    await gesture.moveBy(const Offset(40, 0));
    await tester.pump();
    expect(backend.applied, hasLength(1));
    expect(saved, isEmpty);
    expect(controller.settings.gains[0], 0);
    expect(tester.widget<Slider>(slider).value, greaterThan(0));
    expect(
      find.byKey(const ValueKey('equalizer-preset-custom')),
      findsOneWidget,
    );
    await gesture.up();
    await tester.pumpAndSettle();
    expect(backend.applied, hasLength(2));
    expect(saved, hasLength(1));
    expect(controller.settings.gains[0], greaterThan(0));
    expect(controller.settings.preset, isNull);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'preamp release saves attenuation and reset preserves enablement',
    (tester) async {
      final backend = _Backend();
      final controller = EqualizerController(
        backend: backend,
        initialSettings: EqualizerSettings(enabled: true)
            .applyPreset(EqualizerPreset.rock),
      );
      await pumpPanel(tester, controller);
      final slider = find.byKey(const ValueKey('equalizer-preamp'));
      await tester.ensureVisible(slider);
      final gesture = await tester.startGesture(tester.getCenter(slider));
      await gesture.moveBy(const Offset(-30, 0));
      await tester.pump();
      expect(controller.settings.preampDb, 0);
      expect(backend.applied, hasLength(1));
      await gesture.up();
      await tester.pumpAndSettle();
      expect(controller.settings.preampDb, lessThan(0));
      expect(controller.settings.preampDb, greaterThanOrEqualTo(-12));
      await tester.ensureVisible(find.byKey(const ValueKey('equalizer-reset')));
      await tester.tap(find.byKey(const ValueKey('equalizer-reset')));
      await tester.pumpAndSettle();
      expect(controller.settings, EqualizerSettings(enabled: true));
      expect(
        find.byKey(const ValueKey('equalizer-preset-flat')),
        findsOneWidget,
      );
      expect(find.text('自动预留 0 dB 余量 · 前级合计 0 dB'), findsOneWidget);
    },
  );

  testWidgets('pending native change disables all editing until it completes', (
    tester,
  ) async {
    final backend = _Backend();
    final controller = EqualizerController(
      backend: backend,
      initialSettings: EqualizerSettings(enabled: true),
    );
    await pumpPanel(tester, controller);
    final release = Completer<void>();
    backend.onApply = (_) => release.future;
    final pending = controller.update(
      controller.settings.applyPreset(EqualizerPreset.classical),
    );
    await tester.pump();
    expect(find.text('应用中…'), findsOneWidget);
    expect(
      tester
          .widget<Switch>(find.byKey(const ValueKey('equalizer-enabled')))
          .onChanged,
      isNull,
    );
    expect(
      tester
          .widget<Slider>(find.byKey(const ValueKey('equalizer-band-0')))
          .onChanged,
      isNull,
    );
    expect(
      tester
          .widget<TextButton>(find.byKey(const ValueKey('equalizer-reset')))
          .onPressed,
      isNull,
    );
    expect(
      tester
          .widget<DropdownButtonFormField<String>>(
            find.byType(DropdownButtonFormField<String>),
          )
          .onChanged,
      isNull,
    );
    release.complete();
    await _drainAction(tester, () => pending);
    await tester.pumpAndSettle();
    expect(find.text('应用中…'), findsNothing);
    expect(controller.settings.preset, EqualizerPreset.classical);
  });

  testWidgets(
    'native failure returns to applied curve and retry uses the request',
    (tester) async {
      final backend = _Backend();
      final controller = EqualizerController(
        backend: backend,
        initialSettings: EqualizerSettings(enabled: true),
      );
      await pumpPanel(tester, controller);
      backend.onApply = (_) async => throw StateError('native unavailable');
      await selectPreset(tester, '低音增强');
      expect(controller.settings.preset, EqualizerPreset.flat);
      expect(
        find.byKey(const ValueKey('equalizer-preset-flat')),
        findsOneWidget,
      );
      expect(find.text('均衡器未能生效，请重试或关闭'), findsOneWidget);
      backend.onApply = null;
      await tester.tap(find.byKey(const ValueKey('equalizer-retry')));
      await tester.pumpAndSettle();
      expect(controller.settings.preset, EqualizerPreset.bassBoost);
      expect(find.byKey(const ValueKey('equalizer-error')), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('save failure keeps audible settings and retry persists them', (
    tester,
  ) async {
    var failSave = true;
    String? stored;
    final controller = EqualizerController(
      backend: _Backend(),
      initialSettings: EqualizerSettings(enabled: true),
      saveSettings: (settings) async {
        if (failSave) throw StateError('storage unavailable');
        stored = settings.encode();
      },
    );
    await pumpPanel(tester, controller);
    await selectPreset(tester, '人声');
    expect(controller.settings.preset, EqualizerPreset.vocal);
    expect(find.text('音效已生效，但未能保存设置，请重试'), findsOneWidget);
    failSave = false;
    await tester.tap(find.byKey(const ValueKey('equalizer-retry')));
    await tester.pumpAndSettle();
    expect(EqualizerSettings.tryDecode(stored), controller.settings);
    expect(find.byKey(const ValueKey('equalizer-error')), findsNothing);
  });

  testWidgets(
    'failed startup can save disabled and stay disabled after restart',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(390, 844);
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });
      await loadCaptureFonts(tester);
      final attemptedEnablement = <bool>[];
      final backend = _Backend()
        ..onApply = (settings) async {
          attemptedEnablement.add(settings.enabled);
          if (settings.enabled) throw StateError('saved curve unavailable');
        };
      var stored = EqualizerSettings(enabled: true)
          .applyPreset(EqualizerPreset.bassBoost)
          .encode();
      final controller = EqualizerController(
        backend: backend,
        initialSettings: EqualizerSettings.tryDecode(stored),
        saveSettings: (settings) async => stored = settings.encode(),
      );
      await pumpPanel(tester, controller);
      expect(controller.settings.enabled, isFalse);
      expect(find.text('均衡器未能生效，请重试或关闭'), findsOneWidget);
      final boundary = GlobalKey();
      await tester.pumpWidget(host(controller, boundary: boundary));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(
        tester
            .getRect(
              find.byKey(const ValueKey('equalizer-disable-after-error')),
            )
            .right,
        lessThanOrEqualTo(390),
      );
      await capture(tester, boundary, 'startup-error-390-dark');
      await tester.tap(
        find.byKey(const ValueKey('equalizer-disable-after-error')),
      );
      await tester.pumpAndSettle();
      expect(EqualizerSettings.tryDecode(stored).enabled, isFalse);
      expect(find.byKey(const ValueKey('equalizer-error')), findsNothing);
      final restored = EqualizerController(
        backend: backend,
        initialSettings: EqualizerSettings.tryDecode(stored),
      );
      await _drainAction(tester, restored.initialize);
      expect(restored.settings.enabled, isFalse);
      expect(attemptedEnablement, [true, false, false]);
      await _drainAction(tester, restored.close);
    },
  );

  testWidgets('unsupported backend explains why controls are unavailable', (
    tester,
  ) async {
    final controller = EqualizerController(
      initialSettings: EqualizerSettings(enabled: true),
    );
    await pumpPanel(tester, controller);
    expect(find.text('当前播放引擎不支持均衡器'), findsOneWidget);
    expect(find.byKey(const ValueKey('equalizer-retry')), findsNothing);
    expect(
      tester
          .widget<Switch>(find.byKey(const ValueKey('equalizer-enabled')))
          .onChanged,
      isNull,
    );
    for (final slider in tester.widgetList<Slider>(find.byType(Slider))) {
      expect(slider.onChanged, isNull);
    }
    await tester.pumpWidget(host(null));
    await tester.pumpAndSettle();
    expect(find.text('当前播放引擎不支持均衡器'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  for (final configuration in [
    (size: const Size(390, 844), light: false),
    (size: const Size(1280, 800), light: false),
    (size: const Size(390, 844), light: true),
    (size: const Size(1280, 800), light: true),
  ]) {
    final size = configuration.size;
    final light = configuration.light;
    testWidgets(
      'equalizer fits ${size.width} ${light ? 'light' : 'dark'} without overflow',
      (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = size;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });
        await loadCaptureFonts(tester);
        final controller = EqualizerController(
          backend: _Backend(),
          initialSettings: EqualizerSettings(
            enabled: true,
            preampDb: -2,
          ).applyPreset(EqualizerPreset.vocal),
        );
        await _drainAction(tester, controller.initialize);
        final boundary = GlobalKey();
        await tester.pumpWidget(
          host(controller, light: light, boundary: boundary),
        );
        await tester.pumpAndSettle();
        expect(find.byType(Slider), findsNWidgets(11));
        expect(tester.takeException(), isNull);
        final panel = tester.getRect(
          find.byKey(const ValueKey('equalizer-panel')),
        );
        expect(panel.left, greaterThanOrEqualTo(0));
        expect(panel.right, lessThanOrEqualTo(size.width));
        for (var index = 0; index < 10; index++) {
          final frequency = find.text(EqualizerSettings.frequencyLabels[index]);
          final value = find.byKey(ValueKey('equalizer-band-value-$index'));
          expect(
            tester.getRect(frequency).right,
            lessThan(tester.getRect(value).left),
          );
        }
        expect(
          tester
              .getRect(find.byKey(const ValueKey('equalizer-headroom')))
              .bottom,
          lessThan(size.height),
        );
        await capture(
          tester,
          boundary,
          '${size.width.toInt()}-${light ? 'light' : 'dark'}',
        );
        await tester.pumpWidget(const SizedBox.shrink());
        await _drainAction(tester, controller.close);
      },
    );
  }
}
