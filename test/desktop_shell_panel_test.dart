import 'dart:async';
import 'dart:ui' show AppExitResponse;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/app/app_theme.dart';
import 'package:tuneberth/app/app.dart';
import 'package:tuneberth/core/platform/desktop_exit_coordinator.dart';
import 'package:tuneberth/features/settings/presentation/desktop_shell_panel.dart';

import 'support/desktop_shell_fixture.dart';

class ExitTestObserver extends WidgetsBindingObserver {
  AppExitResponse response = AppExitResponse.exit;
  Completer<void>? gate;
  int notifications = 0;

  @override
  Future<AppExitResponse> didRequestAppExit() async {
    notifications++;
    await gate?.future;
    return response;
  }
}

Future<void> pumpOperation(WidgetTester tester, Future<void> operation) async {
  var done = false;
  Object? failure;
  unawaited(
    operation.then(
      (_) => done = true,
      onError: (Object error) {
        failure = error;
        done = true;
      },
    ),
  );
  for (var i = 0; i < 250 && !done; i++) {
    await tester.pump();
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 1)),
    );
  }
  expect(done, isTrue, reason: 'Desktop process operation did not drain');
  if (failure != null) throw failure!;
}

void main() {
  Future<DesktopShellFixture> fixture(
    WidgetTester tester, {
    bool initialize = true,
  }) async {
    final f = (await tester.runAsync(
      () => DesktopShellFixture.create(initializeTray: initialize),
    ))!;
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      await pumpOperation(tester, f.close());
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });
    return f;
  }

  Widget host(DesktopShellFixture f, {bool light = false, double scale = 1}) =>
      MaterialApp(
        theme: light ? AppTheme.light : AppTheme.dark,
        home: Builder(
          builder: (context) => MediaQuery(
            data: MediaQuery.of(context).copyWith(
              textScaler: TextScaler.linear(scale),
              disableAnimations: true,
            ),
            child: Scaffold(
              body: SingleChildScrollView(
                child: DesktopShellPanel(controller: f.shell),
              ),
            ),
          ),
        ),
      );

  for (final light in [false, true]) {
    testWidgets(
      'desktop policy fits large text in ${light ? 'light' : 'dark'} theme',
      (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(375, 812);
        final f = await fixture(tester);
        await tester.pumpWidget(host(f, light: light, scale: 2.5));
        await tester.pumpAndSettle();
        expect(find.text('桌面后台播放'), findsOneWidget);
        expect(find.text('关闭窗口后继续播放'), findsOneWidget);
        final control = tester.widget<SwitchListTile>(
          find.byKey(const ValueKey('close-to-tray-switch')),
        );
        expect(control.value, isFalse);
        expect(control.onChanged, isNotNull);
        expect(tester.takeException(), isNull);
        await tester.ensureVisible(find.byKey(const ValueKey('hide-to-tray')));
        await tester.pumpAndSettle();
        expect(
          tester
              .widget<OutlinedButton>(
                find.byKey(const ValueKey('hide-to-tray')),
              )
              .onPressed,
          isNotNull,
        );
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets(
    'unavailable and connecting trays disable hiding and expose a working retry',
    (tester) async {
      final f = await fixture(tester, initialize: false);
      await tester.pumpWidget(host(f));
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<SwitchListTile>(
              find.byKey(const ValueKey('close-to-tray-switch')),
            )
            .onChanged,
        isNull,
      );
      expect(
        tester
            .widget<OutlinedButton>(find.byKey(const ValueKey('hide-to-tray')))
            .onPressed,
        isNull,
      );
      f.tray.initializeGate = Completer<void>();
      await tester.tap(find.byKey(const ValueKey('retry-desktop-tray')));
      await tester.pump();
      expect(find.text('正在连接系统托盘…'), findsOneWidget);
      expect(
        tester
            .widget<OutlinedButton>(
              find.byKey(const ValueKey('retry-desktop-tray')),
            )
            .onPressed,
        isNull,
      );
      f.tray.initializeGate!.complete();
      await tester.pumpAndSettle();
      expect(f.shell.available, isTrue);
      expect(find.byKey(const ValueKey('retry-desktop-tray')), findsNothing);
      expect(
        tester
            .widget<SwitchListTile>(
              find.byKey(const ValueKey('close-to-tray-switch')),
            )
            .onChanged,
        isNotNull,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'failed persistence remains unchecked, reports failure and permits a retry',
    (tester) async {
      final f = await fixture(tester);
      f.store.onWrite = (key, value) async =>
          key.endsWith('desktop.close_to_tray') ? false : null;
      await tester.pumpWidget(host(f));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('close-to-tray-switch')));
      await tester.pumpAndSettle();
      expect(f.preferences.closeToTray, isFalse);
      expect(
        tester
            .widget<SwitchListTile>(
              find.byKey(const ValueKey('close-to-tray-switch')),
            )
            .value,
        isFalse,
      );
      expect(find.text('操作未完成，请检查托盘状态后重试。'), findsOneWidget);
      f.store.onWrite = null;
      await tester.tap(find.byKey(const ValueKey('close-to-tray-switch')));
      await tester.pumpAndSettle();
      expect(f.preferences.closeToTray, isTrue);
      expect(
        tester
            .widget<SwitchListTile>(
              find.byKey(const ValueKey('close-to-tray-switch')),
            )
            .value,
        isTrue,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'saving and exiting states disable policy controls until their owners acknowledge',
    (tester) async {
      final f = await fixture(tester);
      final write = Completer<void>();
      addTearDown(() {
        if (!write.isCompleted) write.complete();
      });
      f.store.onWrite = (key, value) async {
        if (key.endsWith('desktop.close_to_tray')) await write.future;
        return null;
      };
      await tester.pumpWidget(host(f));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('close-to-tray-switch')));
      await tester.pump();
      expect(
        tester
            .widget<SwitchListTile>(
              find.byKey(const ValueKey('close-to-tray-switch')),
            )
            .onChanged,
        isNull,
      );
      expect(
        tester
            .widget<OutlinedButton>(find.byKey(const ValueKey('hide-to-tray')))
            .onPressed,
        isNull,
      );
      f.engine.disposeGate = Completer<void>();
      await tester.tap(find.byKey(const ValueKey('exit-desktop-player')));
      await tester.pump();
      expect(f.shell.exiting, isTrue);
      expect(
        tester
            .widget<OutlinedButton>(
              find.byKey(const ValueKey('exit-desktop-player')),
            )
            .onPressed,
        isNull,
      );
      expect(f.runtime.isReady, isFalse);
      write.complete();
      await tester.pump();
      f.engine.disposeGate!.complete();
      await pumpOperation(tester, f.shell.close());
      await tester.pumpAndSettle();
      expect(f.engine.disposals, 1);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'framework exit response waits for both audio and tray acknowledgement',
    (tester) async {
      final f = await fixture(tester);
      f.engine.disposeGate = Completer<void>();
      f.tray.closeGate = Completer<void>();
      await tester.pumpWidget(
        TuneberthApp(runtime: f.runtime, desktopShell: f.shell),
      );
      await tester.pumpAndSettle();
      final coordinator = DesktopExitCoordinator(
        notifyObservers: tester.binding.handleRequestAppExit,
        closeProcess: f.shell.close,
      );
      AppExitResponse? response;
      final exit = coordinator.requestExit().then((value) => response = value);
      for (var i = 0; i < 100 && f.engine.disposals == 0; i++) {
        await tester.pump();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 1)),
        );
      }
      expect(f.engine.disposals, 1);
      expect(response, isNull);
      expect(f.runtime.isReady, isFalse);
      f.engine.disposeGate!.complete();
      for (var i = 0; i < 100 && f.tray.closes == 0; i++) {
        await tester.pump();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 1)),
        );
      }
      expect(f.tray.closes, 1);
      expect(response, isNull);
      expect(f.media.disposals, 1);
      f.tray.closeGate!.complete();
      await pumpOperation(tester, exit);
      expect(response, AppExitResponse.exit);
      expect(f.bridge.calls.where((call) => call == 'requestClose'), isEmpty);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'framework fallback cancels an unconfirmed graph close and permits a successful retry',
    (tester) async {
      final f = await fixture(tester, initialize: false);
      f.engine.disposalFailures = 1;
      await tester.pumpWidget(TuneberthApp(runtime: f.runtime));
      await tester.pumpAndSettle();
      final coordinator = DesktopExitCoordinator(
        notifyObservers: tester.binding.handleRequestAppExit,
        closeProcess: f.runtime.close,
      );
      AppExitResponse? response;
      await pumpOperation(
        tester,
        coordinator.requestExit().then((value) => response = value),
      );
      expect(response, AppExitResponse.cancel);
      expect(f.bridge.destroyed, isFalse);
      expect(f.engine.disposals, 1);
      expect(f.media.disposals, 0);
      await pumpOperation(
        tester,
        coordinator.requestExit().then((value) => response = value),
      );
      expect(response, AppExitResponse.exit);
      expect(f.engine.disposals, 2);
      expect(f.media.disposals, 1);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'another framework observer can veto exit before any process resources retire',
    (tester) async {
      final f = await fixture(tester);
      final observer = ExitTestObserver()..response = AppExitResponse.cancel;
      tester.binding.addObserver(observer);
      addTearDown(() => tester.binding.removeObserver(observer));
      await tester.pumpWidget(
        TuneberthApp(runtime: f.runtime, desktopShell: f.shell),
      );
      await tester.pumpAndSettle();
      var closes = 0;
      final coordinator = DesktopExitCoordinator(
        notifyObservers: tester.binding.handleRequestAppExit,
        closeProcess: () async {
          closes++;
          await f.shell.close();
        },
      );
      AppExitResponse? response;
      await pumpOperation(
        tester,
        coordinator.requestExit().then((value) => response = value),
      );
      expect(response, AppExitResponse.cancel);
      expect(closes, 0);
      expect(observer.notifications, 1);
      expect(f.runtime.isReady, isTrue);
      expect(f.engine.disposals, 0);
      expect(f.tray.closes, 0);
      expect(await tester.runAsync(f.endpoint.exists), isTrue);
      observer.response = AppExitResponse.exit;
      await pumpOperation(
        tester,
        coordinator.requestExit().then((value) => response = value),
      );
      expect(response, AppExitResponse.exit);
      expect(observer.notifications, 2);
      expect(closes, 1);
      expect(f.engine.disposals, 1);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'concurrent framework exits share one asynchronous notification and process drain',
    (tester) async {
      final f = await fixture(tester);
      final observer = ExitTestObserver()..gate = Completer<void>();
      tester.binding.addObserver(observer);
      addTearDown(() {
        if (!observer.gate!.isCompleted) observer.gate!.complete();
        tester.binding.removeObserver(observer);
      });
      await tester.pumpWidget(
        TuneberthApp(runtime: f.runtime, desktopShell: f.shell),
      );
      await tester.pumpAndSettle();
      f.engine.disposeGate = Completer<void>();
      var closes = 0;
      final coordinator = DesktopExitCoordinator(
        notifyObservers: tester.binding.handleRequestAppExit,
        closeProcess: () async {
          closes++;
          await f.shell.close();
        },
      );
      final first = coordinator.requestExit();
      final second = coordinator.requestExit();
      await tester.pump();
      expect(observer.notifications, 1);
      expect(closes, 0);
      expect(f.runtime.isReady, isTrue);
      observer.gate!.complete();
      for (var i = 0; i < 250 && f.engine.disposals == 0; i++) {
        await tester.pump();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 1)),
        );
      }
      expect(observer.notifications, 1);
      expect(closes, 1);
      expect(f.engine.disposals, 1);
      f.engine.disposeGate!.complete();
      List<AppExitResponse>? responses;
      await pumpOperation(
        tester,
        Future.wait([first, second]).then((value) => responses = value),
      );
      expect(responses, [AppExitResponse.exit, AppExitResponse.exit]);
      expect(f.media.disposals, 1);
      expect(f.tray.closes, 1);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'a failed exit keeps a visible retry and disables hiding the retired player',
    (tester) async {
      final f = await fixture(tester);
      f.engine.disposalFailures = 1;
      await tester.pumpWidget(host(f));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('exit-desktop-player')));
      for (
        var i = 0;
        i < 200 && (f.engine.disposals == 0 || f.shell.exiting);
        i++
      ) {
        await tester.pump();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 1)),
        );
      }
      await tester.pumpAndSettle();
      expect(f.engine.disposals, 1);
      expect(f.bridge.visible, isTrue);
      expect(f.bridge.destroyed, isFalse);
      expect(f.runtime.isReady, isFalse);
      expect(
        tester
            .widget<OutlinedButton>(find.byKey(const ValueKey('hide-to-tray')))
            .onPressed,
        isNull,
      );
      expect(
        tester
            .widget<OutlinedButton>(
              find.byKey(const ValueKey('exit-desktop-player')),
            )
            .onPressed,
        isNotNull,
      );
      await tester.tap(find.byKey(const ValueKey('exit-desktop-player')));
      await pumpOperation(tester, f.shell.close());
      await tester.pumpAndSettle();
      expect(f.engine.disposals, 2);
      expect(f.media.disposals, 1);
      expect(tester.takeException(), isNull);
    },
  );
}
