import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tuneberth/app/app.dart';
import 'package:tuneberth/app/app_dependencies.dart';
import 'package:tuneberth/app/app_shell.dart';
import 'package:tuneberth/app/app_theme.dart';
import 'package:tuneberth/core/storage/app_preferences.dart';

Future<void> _drain(WidgetTester tester, Future<void> future) async {
  var done = false;
  Object? failure;
  StackTrace? trace;
  unawaited(
    future.then(
      (_) => done = true,
      onError: (Object error, StackTrace stack) {
        failure = error;
        trace = stack;
        done = true;
      },
    ),
  );
  for (var attempt = 0; attempt < 100 && !done; attempt++) {
    await tester.pump();
  }
  expect(done, isTrue, reason: 'Audio file opener did not drain');
  if (failure != null) Error.throwWithStackTrace(failure!, trace!);
}

Future<void> _capture(
  WidgetTester tester,
  GlobalKey boundary,
  String name,
) async {
  final destination = Platform.environment['TUNEBERTH_CAPTURE_DIR'];
  if (destination == null) return;
  final render =
      boundary.currentContext!.findRenderObject() as RenderRepaintBoundary;
  await tester.runAsync(() async {
    final image = await render.toImage(pixelRatio: 1);
    try {
      final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
      await Directory(destination).create(recursive: true);
      await File('$destination/$name.png')
          .writeAsBytes(bytes!.buffer.asUint8List());
    } finally {
      image.dispose();
    }
  });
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

  Widget host(AppDependencies deps, bool light) {
    if (!captureFontsLoaded) return TuneberthApp(dependencies: deps);
    final base = light ? AppTheme.light : AppTheme.dark;
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      locale: const Locale('zh', 'CN'),
      supportedLocales: const [Locale('zh', 'CN')],
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      theme: base.copyWith(
        textTheme: base.textTheme.apply(fontFamily: 'Microsoft YaHei'),
      ),
      home: AppShell(
        themeMode: light ? ThemeMode.light : ThemeMode.dark,
        onThemeModeChanged: (_) {},
        dependencies: deps,
      ),
    );
  }

  for (final width in [390.0, 1280.0]) {
    for (final light in [false, true]) {
      testWidgets(
        'audio file entry fits $width ${light ? 'light' : 'dark'} and prevents duplicate pickers',
        (tester) async {
          tester.view.devicePixelRatio = 1;
          tester.view.physicalSize = Size(width, 844);
          SharedPreferences.setMockInitialValues({});
          final preferences = AppPreferences.fromSharedPreferences(
            await SharedPreferences.getInstance(),
          );
          await preferences.setThemeMode(
            light ? ThemeMode.light : ThemeMode.dark,
          );
          final pending = Completer<List<String>>();
          var picks = 0;
          final deps = AppDependencies.createInMemory(
            preferences: preferences,
            audioFilesPicker: () {
              picks++;
              return pending.future;
            },
          );
          addTearDown(() async {
            if (!pending.isCompleted) pending.complete([]);
            await tester.pumpWidget(const SizedBox.shrink());
            await _drain(tester, deps.dispose());
            tester.view.resetPhysicalSize();
            tester.view.resetDevicePixelRatio();
          });
          final boundary = GlobalKey();
          await loadCaptureFonts(tester);
          await tester.pumpWidget(
            RepaintBoundary(key: boundary, child: host(deps, light)),
          );
          await tester.pumpAndSettle();
          expect(
            find.byKey(const ValueKey('open-audio-files')),
            findsOneWidget,
          );
          expect(find.text('音乐来源'), findsOneWidget);
          expect(find.text('打开音频文件'), findsOneWidget);
          expect(find.text('打开音频文件、添加本地文件夹，或连接 115 账号。'), findsOneWidget);
          expect(picks, 0);
          await _capture(
            tester,
            boundary,
            'audio-open-${width.toInt()}-${light ? 'light' : 'dark'}',
          );
          await tester.tap(find.text('打开音频文件'));
          await tester.pump();
          expect(picks, 1);
          expect(
            tester
                .widget<FilledButton>(
                  find.widgetWithText(FilledButton, '正在打开音频…'),
                )
                .onPressed,
            isNull,
          );
          expect(
            tester
                .widget<IconButton>(
                  find.byKey(const ValueKey('open-audio-files')),
                )
                .onPressed,
            isNull,
          );
          await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
          await tester.sendKeyEvent(LogicalKeyboardKey.keyO);
          await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
          await tester.pump();
          expect(picks, 1);
          expect(tester.takeException(), isNull);
          pending.complete([]);
          await tester.pumpAndSettle();
          expect(
            tester
                .widget<IconButton>(
                  find.byKey(const ValueKey('open-audio-files')),
                )
                .onPressed,
            isNotNull,
          );
        },
      );
    }
  }

  testWidgets('Ctrl+O remains reachable outside the library', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 844);
    var calls = 0;
    final deps = AppDependencies.createInMemory(
      audioFilesPicker: () async {
        calls++;
        return [];
      },
    );
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      await _drain(tester, deps.dispose());
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });
    await tester.pumpWidget(TuneberthApp(dependencies: deps));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('navigation-favorites')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('open-audio-files')), findsNothing);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyO);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();
    expect(calls, 1);
    expect(find.text('还没有收藏的歌曲'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
