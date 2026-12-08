import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tuneberth/app/app_theme.dart';
import 'package:tuneberth/core/storage/app_preferences.dart';
import 'package:tuneberth/features/playback/domain/crossfade_control.dart';
import 'package:tuneberth/features/playback/presentation/crossfade_controller.dart';
import 'package:tuneberth/features/playback/presentation/crossfade_panel.dart';

class _Backend implements CrossfadeControl {
  Future<void> Function(CrossfadeSettings)? onApply;
  @override
  CrossfadeSettings crossfadeSettings = const CrossfadeSettings();
  @override
  CrossfadeCapability get crossfadeCapability => const CrossfadeCapability(
    available: false,
    unavailableReason: '尚未加载本机文件',
  );
  @override
  Duration get successorPreparationLeadTime => const Duration(seconds: 5);
  @override
  Stream<OutgoingPlaybackEnded> get outgoingPlaybackEnded =>
      const Stream.empty();
  @override
  Future<void> finishOutgoingPlayback() async {}
  @override
  Future<void> setCrossfadeSettings(CrossfadeSettings settings) async {
    await onApply?.call(settings);
    crossfadeSettings = settings;
  }
}

Future<void> _drain(WidgetTester tester, Future<void> Function() action) async {
  var done = false;
  Object? failure;
  StackTrace? stack;
  unawaited(
    Future<void>.sync(action).then(
      (_) => done = true,
      onError: (Object error, StackTrace trace) {
        failure = error;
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
  expect(done, isTrue, reason: 'Crossfade widget operation did not drain');
  if (failure != null) Error.throwWithStackTrace(failure!, stack!);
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
    CrossfadeController? controller, {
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
                child: CrossfadePanel(controller: controller),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Future<void> mount(
    WidgetTester tester,
    CrossfadeController controller,
  ) async {
    await _drain(tester, controller.initialize);
    await tester.pumpWidget(host(controller));
    await tester.pumpAndSettle();
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      await _drain(tester, controller.close);
    });
  }

  Future<void> selectDuration(WidgetTester tester, String label) async {
    await tester.tap(find.byType(DropdownButtonFormField<Duration>));
    await tester.pumpAndSettle();
    await tester.tap(find.text(label).last);
    await tester.pumpAndSettle();
  }

  testWidgets('unsupported host explains scope with disabled controls', (
    tester,
  ) async {
    await tester.pumpWidget(host(null));
    expect(
      tester.widget<SwitchListTile>(find.byType(SwitchListTile)).onChanged,
      isNull,
    );
    expect(
      tester
          .widget<DropdownButtonFormField<Duration>>(
            find.byType(DropdownButtonFormField<Duration>),
          )
          .onChanged,
      isNull,
    );
    expect(find.textContaining('当前播放输出未提供交叉淡化'), findsOneWidget);
    expect(find.byKey(const ValueKey('crossfade-retry')), findsNothing);
  });

  testWidgets('empty queue can configure and persist then restore settings', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final preferences = (await tester.runAsync(AppPreferences.load))!;
    final backend = _Backend();
    final controller = CrossfadeController(
      backend: backend,
      saveSettings: preferences.setCrossfade,
    );
    await mount(tester, controller);
    expect(
      tester.widget<SwitchListTile>(find.byType(SwitchListTile)).value,
      isFalse,
    );
    expect(
      find.byKey(const ValueKey('crossfade-experimental')),
      findsOneWidget,
    );
    await tester.tap(find.byType(SwitchListTile));
    await tester.pumpAndSettle();
    await selectDuration(tester, '6 秒');
    expect(
      backend.crossfadeSettings,
      const CrossfadeSettings(enabled: true, duration: Duration(seconds: 6)),
    );
    final fresh = (await tester.runAsync(AppPreferences.load))!;
    final restored = CrossfadeController(
      backend: _Backend(),
      initialSettings: fresh.crossfade,
    );
    await _drain(tester, restored.initialize);
    expect(restored.settings, backend.crossfadeSettings);
    await _drain(tester, restored.close);
  });

  testWidgets('pending change disables controls and keeps confirmed switch', (
    tester,
  ) async {
    final backend = _Backend();
    final controller = CrossfadeController(backend: backend);
    await mount(tester, controller);
    final release = Completer<void>();
    backend.onApply = (_) => release.future;
    await tester.tap(find.byType(SwitchListTile));
    await tester.pump();
    expect(find.text('应用中…'), findsOneWidget);
    final toggle = tester.widget<SwitchListTile>(find.byType(SwitchListTile));
    expect(toggle.value, isFalse);
    expect(toggle.onChanged, isNull);
    release.complete();
    await tester.pumpAndSettle();
    expect(
      tester.widget<SwitchListTile>(find.byType(SwitchListTile)).value,
      isTrue,
    );
  });

  testWidgets('failure shows retry and retry applies the rejected request', (
    tester,
  ) async {
    final backend = _Backend();
    final controller = CrossfadeController(backend: backend);
    await mount(tester, controller);
    backend.onApply = (_) async => throw StateError('Native rejected');
    await tester.tap(find.byType(SwitchListTile));
    await tester.pumpAndSettle();
    expect(
      tester.widget<SwitchListTile>(find.byType(SwitchListTile)).value,
      isFalse,
    );
    expect(find.byKey(const ValueKey('crossfade-error')), findsOneWidget);
    backend.onApply = null;
    await tester.tap(find.byKey(const ValueKey('crossfade-retry')));
    await tester.pumpAndSettle();
    expect(
      tester.widget<SwitchListTile>(find.byType(SwitchListTile)).value,
      isTrue,
    );
    expect(find.byKey(const ValueKey('crossfade-error')), findsNothing);
  });

  testWidgets(
    'persistence failure keeps applied setting and allows safe disable',
    (tester) async {
      var failSave = true;
      final controller = CrossfadeController(
        backend: _Backend(),
        saveSettings: (_) async {
          if (failSave) throw StateError('Disk unavailable');
        },
      );
      await mount(tester, controller);
      await tester.tap(find.byType(SwitchListTile));
      await tester.pumpAndSettle();
      expect(
        tester.widget<SwitchListTile>(find.byType(SwitchListTile)).value,
        isTrue,
      );
      expect(find.textContaining('未能保存设置'), findsOneWidget);
      failSave = false;
      await tester.tap(
        find.byKey(const ValueKey('crossfade-disable-after-error')),
      );
      await tester.pumpAndSettle();
      expect(controller.settings.enabled, isFalse);
      expect(find.byKey(const ValueKey('crossfade-error')), findsNothing);
    },
  );

  testWidgets(
    'custom restored duration is displayed without rounding or loss',
    (tester) async {
      const custom = CrossfadeSettings(
        duration: Duration(microseconds: 123456),
      );
      final controller = CrossfadeController(
        backend: _Backend(),
        initialSettings: custom,
      );
      await mount(tester, controller);
      expect(find.text('0.123456 秒'), findsOneWidget);
      expect(
        tester
            .widget<DropdownButtonFormField<Duration>>(
              find.byType(DropdownButtonFormField<Duration>),
            )
            .initialValue,
        custom.duration,
      );
      await tester.tap(find.byType(SwitchListTile));
      await tester.pumpAndSettle();
      expect(controller.settings.duration, custom.duration);
    },
  );

  for (final width in [390.0, 1280.0]) {
    for (final light in [false, true]) {
      testWidgets('crossfade fits $width ${light ? 'light' : 'dark'}', (
        tester,
      ) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = Size(width, 844);
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });
        await loadCaptureFonts(tester);
        final controller = CrossfadeController(
          backend: _Backend(),
          initialSettings: const CrossfadeSettings(enabled: true),
        );
        await mount(tester, controller);
        final boundary = GlobalKey();
        await tester.pumpWidget(
          host(controller, light: light, boundary: boundary),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(
          tester.getRect(find.byType(DropdownButtonFormField<Duration>)).right,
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
                '$output/crossfade-${width.toInt()}-${light ? 'light' : 'dark'}.png',
              ).writeAsBytes(data!.buffer.asUint8List());
            } finally {
              image.dispose();
            }
          });
        }
      });
    }
  }
}
