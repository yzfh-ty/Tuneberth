import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'app/app.dart';
import 'app/app_process_services.dart';
import 'app/app_runtime_host.dart';
import 'app/app_startup_controller.dart';
import 'app/android_startup_app.dart';
import 'app/desktop_shell_controller.dart';
import 'app/tuneberth_widgets_binding.dart';
import 'core/owner/android_owner_runtime.dart';
import 'core/platform/desktop_instance.dart';
import 'core/platform/desktop_window.dart';
import 'core/platform/native_desktop_tray.dart';
import 'core/storage/app_preferences.dart';
import 'features/library/data/audio_file_arguments.dart';

@pragma('vm:entry-point')
Future<void> tuneberthOwnerMain() => runAndroidOwnerRuntime();

Future<void> main(List<String> arguments) async {
  final binding = TuneberthWidgetsBinding();
  final initialPaths = AudioFileArguments.parse(arguments);
  if (Platform.isAndroid) {
    final startup = AppStartupController(
      createRuntime: () => AppRuntimeHost(
        process: AppProcessServices.live(),
        initialAudioPaths: initialPaths,
      ),
    );
    binding.closeProcess = startup.close;
    runApp(
      AndroidStartupApp(
        controller: startup,
        onExit: () async {
          await startup.close();
          await SystemNavigator.pop();
        },
      ),
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      unawaited(startup.start().catchError((Object _) {}));
    });
    return;
  }
  final window = DesktopWindow();
  DesktopInstance? desktop;
  if (DesktopWindow.isSupported) {
    try {
      final support = await getApplicationSupportDirectory();
      final directory = Directory(p.join(support.path, 'desktop_instance'));
      await window.prepareInstanceDirectory(directory);
      desktop = await DesktopInstance.start(
        directory: directory,
        paths: initialPaths,
        onForwarding: window.allowForeground,
      );
      if (desktop == null) exit(0);
    } catch (error) {
      final message = error is DesktopInstanceException
          ? error.message
          : '无法安全启动听泊，请检查应用数据目录后重试。';
      await _failDesktopStartup(window, message);
    }
  }
  final process = AppProcessServices.live(desktopInstance: desktop);
  DesktopShellController? desktopShell;
  final runtime = AppRuntimeHost(
    process: process,
    activateWindow: desktop == null
        ? null
        : () async {
            final shell = desktopShell;
            if (shell == null) {
              await window.activate();
            } else {
              await shell.showWindow();
            }
          },
    initialAudioPaths: initialPaths,
  );
  binding.closeProcess = () async {
    final shell = desktopShell;
    if (shell == null) {
      await runtime.close();
    } else {
      await shell.close();
    }
  };
  if (desktop != null) {
    desktopShell = DesktopShellController(
      runtime: runtime,
      window: window,
      tray: NativeDesktopTray(),
      preferences: await AppPreferences.load(),
    );
    window.setWindowCloseHandler(desktopShell.handleWindowClose);
  }
  try {
    await runtime.start();
  } catch (_) {
    try {
      if (desktopShell == null) {
        await runtime.close();
      } else {
        await desktopShell.close();
      }
    } catch (_) {
      debugPrint('播放器初始化失败，实例收尾未完成');
    }
    if (DesktopWindow.isSupported) {
      await _failDesktopStartup(window, '听泊初始化失败，未能打开音频。请检查应用数据目录后重新启动。');
    }
    rethrow;
  }
  runApp(TuneberthApp(runtime: runtime, desktopShell: desktopShell));
  if (desktopShell != null) {
    // Tray failures do not block the player or hide its first window.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      unawaited(desktopShell!.initialize());
    });
  }
}

Future<Never> _failDesktopStartup(DesktopWindow window, String message) async {
  try {
    await window.showStartupError(message);
  } catch (_) {
    stderr.writeln(message);
  }
  exit(1);
}
