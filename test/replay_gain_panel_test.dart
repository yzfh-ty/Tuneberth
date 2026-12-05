import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/app/app_theme.dart';
import 'package:tuneberth/features/playback/domain/replay_gain_settings.dart';
import 'package:tuneberth/features/playback/presentation/replay_gain_controller.dart';
import 'package:tuneberth/features/playback/presentation/replay_gain_panel.dart';

final class _Backend implements AudioReplayGainBackend {
  final applied = <ReplayGainSettings>[];
  Future<void> Function(ReplayGainSettings)? onApply;

  @override
  Future<void> apply(ReplayGainSettings settings) async {
    await onApply?.call(settings);
    applied.add(settings);
  }
}

/// Completed SDK futures can cross the real and widget-test zones. Drain both
/// while closing, so a fake-zone continuation cannot strand the test binding.
Future<void> _drainWidgetAction(
  WidgetTester tester,
  Future<void> Function() action,
) async {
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
  expect(done, isTrue, reason: 'ReplayGain widget cleanup did not finish');
  if (failure != null) Error.throwWithStackTrace(failure!, trace!);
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

  Widget host(
    ReplayGainController? controller, {
    bool light = false,
    GlobalKey? boundary,
  }) {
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
          body: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: Align(
              alignment: Alignment.topLeft,
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 720),
                child: ReplayGainPanel(controller: controller),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Future<Future<void> Function()> pumpPanel(
    WidgetTester tester,
    ReplayGainController controller,
  ) async {
    await controller.initialize();
    await tester.pumpWidget(host(controller));
    await tester.pumpAndSettle();
    Future<void>? closing;
    Future<void> close() async {
      await tester.pumpWidget(const SizedBox.shrink());
      await _drainWidgetAction(tester, () => closing ??= controller.close());
    }

    addTearDown(close);
    return close;
  }

  Future<void> selectMode(WidgetTester tester, String label) async {
    await tester.tap(find.byType(DropdownButtonFormField<ReplayGainMode>));
    await tester.pumpAndSettle();
    await tester.tap(find.text(label).last);
    await tester.pumpAndSettle();
  }

  testWidgets('unsupported engine shows an explanation and disabled selector', (
    tester,
  ) async {
    await tester.pumpWidget(host(null));
    expect(find.text('当前播放引擎不支持 ReplayGain 响度均衡'), findsOneWidget);
    expect(
      tester
          .widget<DropdownButtonFormField<ReplayGainMode>>(
            find.byType(DropdownButtonFormField<ReplayGainMode>),
          )
          .onChanged,
      isNull,
    );
    expect(find.byType(Slider), findsNothing);
  });

  testWidgets(
    'mode changes preserve adjustments through disable and re-enable',
    (tester) async {
      final saved = <ReplayGainSettings>[];
      final controller = ReplayGainController(
        backend: _Backend(),
        initialSettings: ReplayGainSettings(preampDb: -2, fallbackDb: -3),
        saveSettings: (settings) async => saved.add(settings),
      );
      final close = await pumpPanel(tester, controller);
      await selectMode(tester, '按专辑');
      expect(controller.settings.mode, ReplayGainMode.album);
      await tester.tap(find.text('高级调整'));
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<Slider>(find.byKey(const ValueKey('replaygain-preamp')))
            .value,
        -2,
      );
      expect(
        tester
            .widget<Slider>(find.byKey(const ValueKey('replaygain-fallback')))
            .value,
        -3,
      );
      await selectMode(tester, '关闭');
      expect(find.byType(Slider), findsNothing);
      await selectMode(tester, '按曲目');
      expect(controller.settings.preampDb, -2);
      expect(controller.settings.fallbackDb, -3);
      expect(saved.map((item) => item.mode), [
        ReplayGainMode.album,
        ReplayGainMode.off,
        ReplayGainMode.track,
      ]);
      await close();
    },
  );

  testWidgets(
    'slider drags stay local until release and clipping switch persists',
    (tester) async {
      final backend = _Backend();
      final controller = ReplayGainController(
        backend: backend,
        initialSettings: ReplayGainSettings(mode: ReplayGainMode.track),
      );
      final close = await pumpPanel(tester, controller);
      await tester.tap(find.text('高级调整'));
      await tester.pumpAndSettle();
      final slider = tester.widget<Slider>(
        find.byKey(const ValueKey('replaygain-preamp')),
      );
      slider.onChanged!(-4);
      await tester.pump();
      expect(controller.settings.preampDb, 0);
      expect(backend.applied.length, 1);
      tester
          .widget<Slider>(find.byKey(const ValueKey('replaygain-preamp')))
          .onChangeEnd!(-4);
      await tester.pumpAndSettle();
      expect(controller.settings.preampDb, -4);
      await tester.tap(
        find.byKey(const ValueKey('replaygain-prevent-clipping')),
      );
      await tester.pumpAndSettle();
      expect(controller.settings.preventClipping, isFalse);
      await close();
    },
  );

  testWidgets(
    'pending native change disables controls without publishing early',
    (tester) async {
      final backend = _Backend();
      final controller = ReplayGainController(backend: backend);
      final close = await pumpPanel(tester, controller);
      final release = Completer<void>();
      backend.onApply = (_) => release.future;
      final updating = controller.update(
        ReplayGainSettings(mode: ReplayGainMode.album),
      );
      try {
        await tester.pump();
        expect(find.text('应用中…'), findsOneWidget);
        expect(controller.settings.mode, ReplayGainMode.off);
        expect(
          tester
              .widget<DropdownButtonFormField<ReplayGainMode>>(
                find.byType(DropdownButtonFormField<ReplayGainMode>),
              )
              .onChanged,
          isNull,
        );
      } finally {
        release.complete();
        await updating;
      }
      await tester.pumpAndSettle();
      expect(controller.settings.mode, ReplayGainMode.album);
      await close();
    },
  );

  testWidgets(
    'failed mode change returns to confirmed state and can retry or disable',
    (tester) async {
      final backend = _Backend();
      final controller = ReplayGainController(backend: backend);
      final close = await pumpPanel(tester, controller);
      backend.onApply = (_) async => throw StateError('Native rejected');
      await selectMode(tester, '按专辑');
      expect(controller.settings.mode, ReplayGainMode.off);
      expect(find.byKey(const ValueKey('replaygain-mode-off')), findsOneWidget);
      expect(find.byKey(const ValueKey('replaygain-error')), findsOneWidget);
      backend.onApply = null;
      await tester.tap(find.byKey(const ValueKey('replaygain-retry')));
      await tester.pumpAndSettle();
      expect(controller.settings.mode, ReplayGainMode.album);
      backend.onApply = (_) async =>
          throw const ReplayGainStateUnknownException();
      await selectMode(tester, '按曲目');
      expect(find.byKey(const ValueKey('replaygain-error')), findsOneWidget);
      backend.onApply = null;
      await tester.tap(
        find.byKey(const ValueKey('replaygain-disable-after-error')),
      );
      await tester.pumpAndSettle();
      expect(controller.settings.mode, ReplayGainMode.off);
      expect(controller.errorMessage, isNull);
      await close();
    },
  );

  for (final width in [390.0, 1280.0]) {
    for (final light in [false, true]) {
      testWidgets('ReplayGain fits $width ${light ? 'light' : 'dark'}', (
        tester,
      ) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = Size(width, 844);
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });
        await loadCaptureFonts(tester);
        final controller = ReplayGainController(
          backend: _Backend(),
          initialSettings: ReplayGainSettings(
            mode: ReplayGainMode.album,
            preampDb: -2,
          ),
        );
        final close = await pumpPanel(tester, controller);
        final boundary = GlobalKey();
        await tester.pumpWidget(
          host(controller, light: light, boundary: boundary),
        );
        await tester.tap(find.text('高级调整'));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(
          tester.getRect(find.byKey(const ValueKey('replaygain-preamp'))).right,
          lessThanOrEqualTo(width),
        );
        final output = Platform.environment['TUNEBERTH_CAPTURE_DIR'];
        if (output != null) {
          final render =
              boundary.currentContext!.findRenderObject()!
                  as RenderRepaintBoundary;
          await tester.runAsync(() async {
            final image = await render.toImage(pixelRatio: 1);
            try {
              final data = await image.toByteData(
                format: ui.ImageByteFormat.png,
              );
              await Directory(output).create(recursive: true);
              await File(
                '$output/replaygain-${width.toInt()}-${light ? 'light' : 'dark'}.png',
              ).writeAsBytes(data!.buffer.asUint8List());
            } finally {
              image.dispose();
            }
          });
        }
        await close();
      });
    }
  }
}
