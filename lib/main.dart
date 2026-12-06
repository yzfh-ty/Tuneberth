import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'app/app.dart';
import 'app/app_process_services.dart';
import 'app/app_runtime_host.dart';
import 'core/owner/android_owner_runtime.dart';
import 'core/platform/desktop_instance.dart';
import 'core/platform/desktop_window.dart';
import 'features/library/data/audio_file_arguments.dart';

@pragma('vm:entry-point')
Future<void> tuneberthOwnerMain() => runAndroidOwnerRuntime();

Future<void> main(List<String> arguments) async {
  WidgetsFlutterBinding.ensureInitialized();
  final initialPaths = AudioFileArguments.parse(arguments);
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
  final runtime = AppRuntimeHost(
    process: process,
    activateWindow: desktop == null ? null : window.activate,
    initialAudioPaths: initialPaths,
  );
  if (desktop != null) window.setCloseHandler(runtime.close);
  try {
    await runtime.start();
  } catch (_) {
    try {
      await runtime.close();
    } catch (_) {
      debugPrint('播放器初始化失败，实例收尾未完成');
    }
    if (DesktopWindow.isSupported) {
      await _failDesktopStartup(window, '听泊初始化失败，未能打开音频。请检查应用数据目录后重新启动。');
    }
    rethrow;
  }
  runApp(TuneberthApp(dependencies: runtime.current));
}

Future<Never> _failDesktopStartup(DesktopWindow window, String message) async {
  try {
    await window.showStartupError(message);
  } catch (_) {
    stderr.writeln(message);
  }
  exit(1);
}
