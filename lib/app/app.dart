import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show SystemNavigator;
import 'package:flutter_localizations/flutter_localizations.dart';

import '../core/backup/backup_archive_import.dart';
import '../features/library/presentation/desktop_audio_drop_target.dart';
import '../features/settings/presentation/backup_restore_page.dart';
import '../features/settings/presentation/device_storage_transition_page.dart';
import 'app_dependencies.dart';
import 'app_runtime_host.dart';
import 'app_shell.dart';
import 'app_theme.dart';
import 'desktop_shell_controller.dart';

class TuneberthApp extends StatefulWidget {
  const TuneberthApp({
    super.key,
    this.dependencies,
    this.runtime,
    this.desktopShell,
    this.pickBackupArchive,
    this.initialAudioPaths = const [],
  }) : assert(dependencies == null || runtime == null);

  final AppDependencies? dependencies;
  final AppRuntimeHost? runtime;
  final DesktopShellController? desktopShell;
  final Future<Uint8List?> Function()? pickBackupArchive;
  final List<String> initialAudioPaths;

  @override
  State<TuneberthApp> createState() => _TuneberthAppState();
}

class _TuneberthAppState extends State<TuneberthApp>
    with WidgetsBindingObserver {
  AppDependencies? _standaloneDependencies;
  late bool _ownsDependencies;
  late ThemeMode _themeMode;
  GlobalKey<NavigatorState> _navigatorKey = GlobalKey<NavigatorState>();
  GlobalKey<ScaffoldMessengerState> _messengerKey =
      GlobalKey<ScaffoldMessengerState>();
  var _lastGeneration = -1;
  var _lastReady = false;
  var _lastDesktopNotice = 0;

  AppDependencies? get _availableDependencies {
    final runtime = widget.runtime;
    return runtime == null
        ? _standaloneDependencies
        : runtime.isReady
        ? runtime.current
        : null;
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _bindInputs();
  }

  void _bindInputs() {
    _lastDesktopNotice = 0;
    _ownsDependencies = widget.runtime == null && widget.dependencies == null;
    _standaloneDependencies = null;
    if (widget.runtime == null) {
      _standaloneDependencies =
          widget.dependencies ?? AppDependencies.createInMemory();
    }
    _themeMode =
        _availableDependencies?.preferences?.themeMode ?? ThemeMode.dark;
    _lastGeneration = widget.runtime?.generation ?? -1;
    _lastReady = widget.runtime?.isReady ?? true;
    widget.runtime?.addListener(_onRuntimeChanged);
    widget.desktopShell?.addListener(_onDesktopShellChanged);
  }

  @override
  void didUpdateWidget(covariant TuneberthApp oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (identical(oldWidget.runtime, widget.runtime) &&
        identical(oldWidget.dependencies, widget.dependencies) &&
        identical(oldWidget.desktopShell, widget.desktopShell)) {
      return;
    }
    oldWidget.runtime?.removeListener(_onRuntimeChanged);
    oldWidget.desktopShell?.removeListener(_onDesktopShellChanged);
    if (_ownsDependencies) unawaited(_standaloneDependencies!.dispose());
    _bindInputs();
    _navigatorKey = GlobalKey<NavigatorState>();
    _messengerKey = GlobalKey<ScaffoldMessengerState>();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    widget.runtime?.removeListener(_onRuntimeChanged);
    widget.desktopShell?.removeListener(_onDesktopShellChanged);
    if (_ownsDependencies) {
      unawaited(_standaloneDependencies!.dispose());
    }
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final dependencies = _availableDependencies;
    if (dependencies == null) return;
    if (state == AppLifecycleState.resumed) {
      unawaited(dependencies.audioFiles.refreshExternalRequests());
    } else {
      unawaited(
        dependencies.playbackCoordinator.flushSession().catchError(
          (Object _) {},
        ),
      );
    }
  }

  void _onDesktopShellChanged() {
    final notice = widget.desktopShell?.notice;
    if (!mounted || notice == null || notice.sequence == _lastDesktopNotice) {
      return;
    }
    _lastDesktopNotice = notice.sequence;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted ||
          widget.desktopShell?.notice?.sequence != notice.sequence) {
        return;
      }
      _messengerKey.currentState
        ?..removeCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text(notice.message)));
    });
    WidgetsBinding.instance.scheduleFrame();
  }

  void _onRuntimeChanged() {
    if (!mounted) return;
    final runtime = widget.runtime!;
    setState(() {
      if (_lastReady != runtime.isReady ||
          _lastGeneration != runtime.generation) {
        // Old dialogs and sheets hold graph controllers too. Replacing only
        // AppShell's key would leave those routes alive in the root navigator.
        _navigatorKey = GlobalKey<NavigatorState>();
        _messengerKey = GlobalKey<ScaffoldMessengerState>();
      }
      if (runtime.isReady && _lastGeneration != runtime.generation) {
        _themeMode = runtime.current.preferences?.themeMode ?? ThemeMode.dark;
      }
      _lastGeneration = runtime.generation;
      _lastReady = runtime.isReady;
    });
  }

  Future<void> _prepareRestore(
    Uint8List bytes,
    AppRuntimeHost expectedRuntime,
    int expectedGeneration,
  ) async {
    final runtime = widget.runtime;
    if (runtime == null ||
        !identical(runtime, expectedRuntime) ||
        !runtime.isReady ||
        runtime.generation != expectedGeneration) {
      throw StateError('播放器暂时无法恢复备份');
    }
    await runtime.prepareRestore(bytes);
  }

  Future<void> _exitRecovery(AppRuntimeHost expectedRuntime) async {
    if (!identical(widget.runtime, expectedRuntime)) {
      throw StateError('此播放器界面已关闭');
    }
    final shell = widget.desktopShell;
    if (shell != null) {
      await shell.requestExit();
      return;
    }
    await expectedRuntime.close();
    if (!mounted || !identical(widget.runtime, expectedRuntime)) return;
    await SystemNavigator.pop();
  }

  void _updateThemeMode(ThemeMode mode) {
    final dependencies = _availableDependencies;
    if (dependencies == null) return;
    setState(() => _themeMode = mode);
    unawaited(dependencies.preferences?.setThemeMode(mode));
  }

  Future<void> _openDroppedAudio(List<String> paths) {
    final runtime = widget.runtime;
    if (runtime != null) {
      if (!runtime.isReady) return Future.error(StateError('播放器暂时无法打开音频'));
      return runtime.openExternalFiles(paths);
    }
    return _standaloneDependencies!.audioFiles.dispatchExternalPaths(paths);
  }

  void _showDropNotice(String message) {
    if (!mounted || _availableDependencies == null) return;
    _messengerKey.currentState
      ?..removeCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  Widget build(BuildContext context) {
    final runtime = widget.runtime;
    final generation = runtime?.generation;
    final reduceMotion = WidgetsBinding
        .instance
        .platformDispatcher
        .accessibilityFeatures
        .disableAnimations;

    return MaterialApp(
      navigatorKey: _navigatorKey,
      scaffoldMessengerKey: _messengerKey,
      title: '听泊 · Tuneberth',
      debugShowCheckedModeBanner: false,
      locale: const Locale('zh', 'CN'),
      supportedLocales: const [Locale('zh', 'CN'), Locale('en')],
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      theme: AppTheme.light,
      darkTheme: AppTheme.dark,
      themeMode: _themeMode,
      themeAnimationDuration: reduceMotion
          ? Duration.zero
          : AppTheme.transitionDuration,
      builder: (context, child) => DesktopAudioDropTarget(
        enabled: _availableDependencies != null,
        onOpen: _openDroppedAudio,
        onNotice: _showDropNotice,
        child: child!,
      ),
      home: switch (_availableDependencies) {
        final dependencies? => AppShell(
          key: widget.runtime == null
              ? null
              : ValueKey(widget.runtime!.generation),
          themeMode: _themeMode,
          onThemeModeChanged: _updateThemeMode,
          dependencies: dependencies,
          applyAndroidOfflineStorage: generation == null
              ? null
              : (expected, planId) {
                  if (!identical(widget.runtime, runtime) ||
                      !runtime!.isReady ||
                      runtime.generation != generation) {
                    return Future.error(StateError('此播放器界面已关闭'));
                  }
                  return runtime.applyAndroidOfflineStorage(expected, planId);
                },
          desktopShell: widget.desktopShell,
          initialAudioPaths: widget.runtime == null
              ? widget.initialAudioPaths
              : const [],
          pickBackupArchive: widget.runtime == null
              ? null
              : widget.pickBackupArchive ?? pickBackupArchive,
          prepareRestore: generation == null
              ? null
              : (bytes) => _prepareRestore(bytes, runtime!, generation),
        ),
        null =>
          widget.runtime!.hasPendingDeviceStorage
              ? DeviceStorageTransitionPage(
                  runtime: widget.runtime!,
                  onExit: () => _exitRecovery(runtime!),
                )
              : BackupRestorePage(
                  runtime: widget.runtime!,
                  onExit: () => _exitRecovery(runtime!),
                ),
      },
    );
  }
}
