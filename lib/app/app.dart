import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';

import 'app_dependencies.dart';
import 'app_shell.dart';
import 'app_theme.dart';

class TuneberthApp extends StatefulWidget {
  const TuneberthApp({super.key, this.dependencies});

  final AppDependencies? dependencies;

  @override
  State<TuneberthApp> createState() => _TuneberthAppState();
}

class _TuneberthAppState extends State<TuneberthApp> {
  late final AppDependencies _dependencies;
  late final bool _ownsDependencies;
  late ThemeMode _themeMode;

  @override
  void initState() {
    super.initState();
    _ownsDependencies = widget.dependencies == null;
    _dependencies = widget.dependencies ?? AppDependencies.createInMemory();
    _themeMode = _dependencies.preferences?.themeMode ?? ThemeMode.dark;
  }

  @override
  void dispose() {
    if (_ownsDependencies) {
      unawaited(_dependencies.dispose());
    }
    super.dispose();
  }

  void _updateThemeMode(ThemeMode mode) {
    setState(() => _themeMode = mode);
    unawaited(_dependencies.preferences?.setThemeMode(mode));
  }

  @override
  Widget build(BuildContext context) {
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
      themeMode: _themeMode,
      themeAnimationDuration: reduceMotion
          ? Duration.zero
          : AppTheme.transitionDuration,
      home: AppShell(
        themeMode: _themeMode,
        onThemeModeChanged: _updateThemeMode,
        dependencies: _dependencies,
      ),
    );
  }
}
