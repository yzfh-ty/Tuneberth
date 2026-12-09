import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';

import 'app.dart';
import 'app_startup_controller.dart';
import 'app_theme.dart';

/// Android renders before its first runtime attempt, including failures that
/// occur before the music library and normal application shell are available.
class AndroidStartupApp extends StatefulWidget {
  const AndroidStartupApp({
    super.key,
    required this.controller,
    required this.onExit,
    this.themeMode = ThemeMode.system,
  });

  final AppStartupController controller;
  final Future<void> Function() onExit;
  final ThemeMode themeMode;

  @override
  State<AndroidStartupApp> createState() => _AndroidStartupAppState();
}

class _AndroidStartupAppState extends State<AndroidStartupApp> {
  bool _exiting = false;
  bool _exitFailed = false;

  Future<void> _exit() async {
    if (_exiting) return;
    setState(() {
      _exiting = true;
      _exitFailed = false;
    });
    try {
      await widget.onExit();
    } catch (_) {
      if (mounted) setState(() => _exitFailed = true);
    } finally {
      if (mounted) setState(() => _exiting = false);
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.controller,
    builder: (context, _) {
      final controller = widget.controller;
      final runtime = controller.runtime;
      if (runtime != null) {
        return TuneberthApp(
          key: ValueKey('android-startup-runtime-${controller.generation}'),
          runtime: runtime,
        );
      }
      final reduceMotion = WidgetsBinding
          .instance
          .platformDispatcher
          .accessibilityFeatures
          .disableAnimations;
      return MaterialApp(
        title: '听泊 · Tuneberth',
        debugShowCheckedModeBanner: false,
        locale: const Locale('zh', 'CN'),
        supportedLocales: const [Locale('zh', 'CN'), Locale('en')],
        localizationsDelegates: GlobalMaterialLocalizations.delegates,
        theme: AppTheme.light,
        darkTheme: AppTheme.dark,
        themeMode: widget.themeMode,
        themeAnimationDuration: reduceMotion
            ? Duration.zero
            : AppTheme.transitionDuration,
        home: _StartupPage(
          controller: controller,
          exiting: _exiting,
          exitFailed: _exitFailed,
          onExit: _exit,
        ),
      );
    },
  );
}

class _StartupPage extends StatelessWidget {
  const _StartupPage({
    required this.controller,
    required this.exiting,
    required this.exitFailed,
    required this.onExit,
  });

  final AppStartupController controller;
  final bool exiting;
  final bool exitFailed;
  final VoidCallback onExit;

  @override
  Widget build(BuildContext context) {
    final phase = controller.phase;
    final failed = phase == AppStartupPhase.failed;
    final closing = phase == AppStartupPhase.closing;
    final closed = phase == AppStartupPhase.closed;
    final closingFailed = phase == AppStartupPhase.closeFailed || exitFailed;
    final busy =
        !closingFailed &&
        (phase == AppStartupPhase.idle ||
            phase == AppStartupPhase.starting ||
            closing ||
            exiting);
    final title = closingFailed
        ? '退出尚未完成'
        : closed
        ? '播放器已关闭'
        : closing || exiting
        ? '正在退出播放器'
        : failed
        ? '听泊暂未能启动'
        : '正在启动听泊';
    final detail = closingFailed
        ? '请重试退出，已保存的资料会保留。'
        : closed
        ? '可以退出应用，稍后重新打开。'
        : closing || exiting
        ? '正在保存已接收的操作并关闭播放器。'
        : controller.cleanupFailure != null
        ? '上一次启动尚未结束，请重试。确认关闭后会重新启动，已保存的资料会保留。'
        : failed
        ? '请检查存储访问或稍后重试。已保存的资料会保留。'
        : '正在打开曲库与播放器，请稍候。';
    final theme = Theme.of(context);
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    return PopScope(
      canPop: false,
      child: Scaffold(
        key: const ValueKey('android-startup-page'),
        body: SafeArea(
          child: Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(24),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 560),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    SizedBox.square(
                      dimension: 48,
                      child: busy
                          ? CircularProgressIndicator(
                              value: reduceMotion ? 0.5 : null,
                              semanticsLabel: title,
                            )
                          : Icon(
                              failed || closingFailed
                                  ? Icons.error_outline
                                  : Icons.music_note_outlined,
                              size: 48,
                              color: theme.colorScheme.primary,
                            ),
                    ),
                    const SizedBox(height: 24),
                    Semantics(
                      liveRegion: true,
                      child: Text(
                        title,
                        key: const ValueKey('android-startup-heading'),
                        textAlign: TextAlign.center,
                        style: theme.textTheme.headlineSmall,
                      ),
                    ),
                    const SizedBox(height: 16),
                    Text(
                      detail,
                      key: const ValueKey('android-startup-detail'),
                      textAlign: TextAlign.center,
                      style: theme.textTheme.bodyLarge,
                    ),
                    const SizedBox(height: 24),
                    if (failed)
                      FilledButton.icon(
                        key: const ValueKey('android-startup-retry'),
                        onPressed: controller.canRetry && !exiting
                            ? () => unawaited(
                                controller.retry().catchError((Object _) {}),
                              )
                            : null,
                        icon: const Icon(Icons.refresh),
                        label: Text(
                          controller.cleanupFailure == null
                              ? '重试启动'
                              : '重试关闭并启动',
                        ),
                      ),
                    if (failed) const SizedBox(height: 16),
                    OutlinedButton.icon(
                      key: const ValueKey('android-startup-exit'),
                      onPressed: exiting || closing ? null : onExit,
                      icon: const Icon(Icons.logout_outlined),
                      label: Text(
                        closingFailed
                            ? '重试退出'
                            : exiting || closing
                            ? '正在退出'
                            : '退出播放器',
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
