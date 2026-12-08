import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';

/// Small native lifecycle bridge; it never owns audio or imports files itself.
final class DesktopWindow {
  DesktopWindow({MethodChannel? channel})
    : _channel = channel ?? const MethodChannel('tuneberth/desktop_window');

  final MethodChannel _channel;
  Future<void> Function()? _close;
  Future<void>? _closing;

  static bool get isSupported => Platform.isWindows || Platform.isLinux;

  Future<void> prepareInstanceDirectory(Directory directory) async {
    await directory.create(recursive: true);
    await _channel.invokeMethod<void>(
      'prepareInstanceDirectory',
      directory.path,
    );
  }

  void setCloseHandler(Future<void> Function() handler) {
    _close = handler;
    _channel.setMethodCallHandler((call) async {
      if (call.method != 'requestClose') throw MissingPluginException();
      await _requestClose();
    });
  }

  Future<void> _requestClose() {
    final existing = _closing;
    if (existing != null) return existing;

    final completion = Completer<void>();
    final operation = completion.future;
    _closing = operation;
    // Keep a successful close terminal, but let a failed drain be retried by
    // a later native close request. Install the shared Future before invoking
    // the handler so synchronous reentry cannot start a second drain.
    unawaited(() async {
      try {
        await _close!();
        completion.complete();
      } catch (error, stack) {
        if (identical(_closing, operation)) _closing = null;
        completion.completeError(error, stack);
      }
    }());
    return operation;
  }

  Future<void> activate() => _channel.invokeMethod<void>('activate');

  Future<void> allowForeground(int processId) =>
      _channel.invokeMethod<void>('allowForeground', processId);

  Future<void> showStartupError(String message) =>
      _channel.invokeMethod<void>('showStartupError', message);
}
