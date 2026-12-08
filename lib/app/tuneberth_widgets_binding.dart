import 'dart:ui' show AppExitResponse;

import 'package:flutter/widgets.dart';

import '../core/platform/desktop_exit_coordinator.dart';

/// The process close handler runs after every framework exit observer. Keeping
/// it outside a widget observer also keeps this responsibility across graph,
/// navigator and route replacement.
class TuneberthWidgetsBinding extends WidgetsFlutterBinding {
  Future<void> Function()? closeProcess;

  late final _exitCoordinator = DesktopExitCoordinator(
    notifyObservers: _notifyExitObservers,
    closeProcess: () async => closeProcess?.call(),
  );

  Future<AppExitResponse> _notifyExitObservers() =>
      super.handleRequestAppExit();

  @override
  Future<AppExitResponse> handleRequestAppExit() =>
      _exitCoordinator.requestExit();
}
