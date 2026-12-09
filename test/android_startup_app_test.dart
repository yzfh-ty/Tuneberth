import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/app/android_startup_app.dart';
import 'package:tuneberth/app/app_dependencies.dart';
import 'package:tuneberth/app/app_process_services.dart';
import 'package:tuneberth/app/app_runtime_host.dart';
import 'package:tuneberth/app/app_startup_controller.dart';
import 'package:tuneberth/features/playback/data/media_kit_playback_engine.dart';
import 'package:tuneberth/features/playback/domain/system_media_session.dart';

AppRuntimeHost _runtime(Future<AppDependencies> Function() createGraph) =>
    AppRuntimeHost(
      process: AppProcessServices(
        createMediaSession: () async => const NoopSystemMediaSession(),
      ),
      createGraph: (_) => createGraph(),
    );

Future<void> _pumpOperation(WidgetTester tester, Future<void> operation) async {
  var done = false;
  Object? failure;
  operation.then<void>(
    (_) => done = true,
    onError: (Object error) {
      failure = error;
      done = true;
    },
  );
  for (var i = 0; !done && i < 1000; i++) {
    await tester.pump();
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 1)),
    );
  }
  expect(done, isTrue);
  if (failure != null) Error.throwWithStackTrace(failure!, StackTrace.current);
  await tester.pump();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('startup progress is visible before the runtime finishes', (
    tester,
  ) async {
    final graph = Completer<AppDependencies>();
    final controller = AppStartupController(
      createRuntime: () => _runtime(() => graph.future),
    );
    addTearDown(() async {
      if (!graph.isCompleted) graph.complete(AppDependencies.createInMemory());
      await tester.pumpWidget(const SizedBox.shrink());
      await _pumpOperation(tester, controller.close());
      controller.dispose();
    });
    await tester.pumpWidget(
      AndroidStartupApp(controller: controller, onExit: controller.close),
    );
    expect(find.text('正在启动听泊'), findsOneWidget);
    final starting = controller.start();
    await tester.pump();
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    expect(find.byKey(const ValueKey('android-startup-retry')), findsNothing);
    graph.complete(AppDependencies.createInMemory());
    await _pumpOperation(tester, starting);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('android-startup-page')), findsNothing);
    expect(find.text('音乐库'), findsWidgets);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('startup error offers retry without exposing provider errors', (
    tester,
  ) async {
    var factories = 0;
    final controller = AppStartupController(
      createRuntime: () {
        factories++;
        return _runtime(() async {
          if (factories == 1) throw StateError('/private/auth/token');
          return AppDependencies.createInMemory(
            playbackEngine: NoopPlaybackEngine(),
          );
        });
      },
    );
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      await _pumpOperation(tester, controller.close());
      controller.dispose();
    });
    await tester.pumpWidget(
      AndroidStartupApp(controller: controller, onExit: controller.close),
    );
    await _pumpOperation(tester, controller.start().catchError((Object _) {}));
    expect(find.text('听泊暂未能启动'), findsOneWidget);
    expect(find.textContaining('/private'), findsNothing);
    await tester.tap(find.byKey(const ValueKey('android-startup-retry')));
    await _pumpOperation(tester, controller.start());
    await tester.pumpAndSettle();
    expect(factories, 2);
    expect(find.byKey(const ValueKey('android-startup-page')), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'exit errors keep a visible retry and suppress duplicate exit requests',
    (tester) async {
      final controller = AppStartupController(
        createRuntime: () =>
            _runtime(() async => throw StateError('Startup failed')),
      );
      final exitGate = Completer<void>();
      var exits = 0;
      addTearDown(() async {
        if (!exitGate.isCompleted) exitGate.complete();
        await tester.pumpWidget(const SizedBox.shrink());
        await _pumpOperation(tester, controller.close());
        controller.dispose();
      });
      await tester.pumpWidget(
        AndroidStartupApp(
          controller: controller,
          onExit: () async {
            exits++;
            if (exits == 1) {
              await exitGate.future;
              throw StateError('Unconfirmed exit');
            }
            await controller.close();
          },
        ),
      );
      await _pumpOperation(
        tester,
        controller.start().catchError((Object _) {}),
      );
      final exit = find.byKey(const ValueKey('android-startup-exit'));
      await tester.tap(exit);
      await tester.pump();
      await tester.tap(exit);
      expect(exits, 1);
      expect(find.text('正在退出'), findsOneWidget);
      exitGate.complete();
      await tester.pumpAndSettle();
      expect(find.text('退出尚未完成'), findsOneWidget);
      expect(find.text('重试退出'), findsOneWidget);
      await tester.tap(exit);
      await _pumpOperation(tester, controller.close());
      expect(exits, 2);
      expect(find.text('播放器已关闭'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  for (final size in [
    const Size(375, 812),
    const Size(812, 375),
    const Size(768, 1024),
  ]) {
    for (final mode in [ThemeMode.light, ThemeMode.dark]) {
      testWidgets(
        'startup failure fits $size in $mode with large text and reduced motion',
        (tester) async {
          tester.view.physicalSize = size;
          tester.view.devicePixelRatio = 1;
          tester.platformDispatcher.textScaleFactorTestValue = 2;
          tester.platformDispatcher.accessibilityFeaturesTestValue =
              const FakeAccessibilityFeatures(disableAnimations: true);
          final controller = AppStartupController(
            createRuntime: () =>
                _runtime(() async => throw StateError('Unavailable storage')),
          );
          addTearDown(() async {
            tester.view.resetPhysicalSize();
            tester.view.resetDevicePixelRatio();
            tester.platformDispatcher.clearTextScaleFactorTestValue();
            tester.platformDispatcher.clearAccessibilityFeaturesTestValue();
            await tester.pumpWidget(const SizedBox.shrink());
            await tester.runAsync(controller.close);
            controller.dispose();
          });
          await tester.pumpWidget(
            AndroidStartupApp(
              controller: controller,
              onExit: controller.close,
              themeMode: mode,
            ),
          );
          expect(
            tester
                .widget<CircularProgressIndicator>(
                  find.byType(CircularProgressIndicator),
                )
                .value,
            0.5,
          );
          await tester.runAsync(
            () => controller.start().catchError((Object _) {}),
          );
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull);
          final retry = find.byKey(const ValueKey('android-startup-retry'));
          await tester.ensureVisible(retry);
          expect(tester.getSize(retry).height, greaterThanOrEqualTo(48));
          final exit = find.byKey(const ValueKey('android-startup-exit'));
          await tester.ensureVisible(exit);
          expect(tester.getSize(exit).height, greaterThanOrEqualTo(48));
          expect(tester.takeException(), isNull);
          await tester.pumpWidget(const SizedBox.shrink());
          // A failed startup Future belongs to the widget test's error zone.
          // Retire it before addTearDown leaves that zone.
          await tester.runAsync(controller.close);
        },
      );
    }
  }
}
