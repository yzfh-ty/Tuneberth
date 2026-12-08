import 'dart:async';
import 'dart:ui' show AppExitResponse;

/// Finish the framework's observer notification before retiring any graph UI.
/// In particular, an async close must not dispose observers that are still in
/// WidgetsBinding's current notification snapshot. Concurrent requests share
/// that complete notification/close attempt; a veto or failure can be retried.
final class DesktopExitCoordinator {
  DesktopExitCoordinator({
    required this.notifyObservers,
    required this.closeProcess,
  });

  final Future<AppExitResponse> Function() notifyObservers;
  final Future<void> Function() closeProcess;
  Future<AppExitResponse>? _request;

  Future<AppExitResponse> requestExit() {
    final existing = _request;
    if (existing != null) return existing;
    final completion = Completer<AppExitResponse>();
    _request = completion.future;
    unawaited(() async {
      var response = AppExitResponse.cancel;
      try {
        if (await notifyObservers() == AppExitResponse.exit) {
          await closeProcess();
          response = AppExitResponse.exit;
        }
      } catch (_) {
        // An unconfirmed process drain never grants native application exit.
      }
      if (response == AppExitResponse.cancel &&
          identical(_request, completion.future)) {
        _request = null;
      }
      completion.complete(response);
    }());
    return completion.future;
  }
}
