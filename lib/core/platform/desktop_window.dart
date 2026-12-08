import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';

enum DesktopCloseAction { hide, exit }

/// Small native lifecycle bridge; it never owns audio or imports files itself.
final class DesktopWindow {
  DesktopWindow({MethodChannel? channel})
    : _channel = channel ?? const MethodChannel('tuneberth/desktop_window');

  final MethodChannel _channel;
  Future<DesktopCloseAction> Function()? _close;
  Future<DesktopCloseAction>? _closing;

  static bool get isSupported => Platform.isWindows || Platform.isLinux;

  Future<void> prepareInstanceDirectory(Directory directory) async {
    await directory.create(recursive: true);
    await _channel.invokeMethod<void>(
      'prepareInstanceDirectory',
      directory.path,
    );
  }

  void setCloseHandler(Future<void> Function() handler) {
    setWindowCloseHandler(() async {
      await handler();
      return DesktopCloseAction.exit;
    });
  }

  void setWindowCloseHandler(Future<DesktopCloseAction> Function() handler) {
    _close = handler;
    _channel.setMethodCallHandler((call) async {
      if (call.method != 'requestClose') throw MissingPluginException();
      return (await _requestClose()).name;
    });
  }

  Future<DesktopCloseAction> _requestClose() {
    final existing = _closing;
    if (existing != null) return existing;

    final completion = Completer<DesktopCloseAction>();
    final operation = completion.future;
    _closing = operation;
    // Keep a successful close terminal, but let a failed drain be retried by
    // a later native close request. Install the shared Future before invoking
    // the handler so synchronous reentry cannot start a second drain.
    unawaited(() async {
      try {
        final action = await _close!();
        if (action == DesktopCloseAction.hide &&
            identical(_closing, operation)) {
          _closing = null;
        }
        completion.complete(action);
      } catch (error, stack) {
        if (identical(_closing, operation)) _closing = null;
        completion.completeError(error, stack);
      }
    }());
    return operation;
  }

  Future<void> activate() => _channel.invokeMethod<void>('activate');

  Future<void> hide() => _channel.invokeMethod<void>('hide');

  /// Posts an ordinary native close request. Its decision and final teardown
  /// still go through the installed process close handler.
  Future<void> requestClose() => _channel.invokeMethod<void>('requestClose');

  Future<void> allowForeground(int processId) =>
      _channel.invokeMethod<void>('allowForeground', processId);

  Future<void> showStartupError(String message) =>
      _channel.invokeMethod<void>('showStartupError', message);
}
