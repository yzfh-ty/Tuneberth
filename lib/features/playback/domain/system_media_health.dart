/// Health of the optional OS media controls, independent from audio playback.
enum SystemMediaStatus {
  initializing,
  ready,
  unconfirmed,
  degraded,
  reconnecting,
  restartRequired,
  closed,
}

enum SystemMediaPlatform { android, windows, linux, other }

final class SystemMediaHealth {
  const SystemMediaHealth({
    required this.status,
    required this.message,
    this.canReconnect = false,
    this.canRepublish = false,
  });

  final SystemMediaStatus status;
  final String message;
  final bool canReconnect;
  final bool canRepublish;

  bool get isBusy =>
      status == SystemMediaStatus.initializing ||
      status == SystemMediaStatus.reconnecting;

  bool get hasError =>
      status == SystemMediaStatus.degraded ||
      status == SystemMediaStatus.restartRequired;
}

/// Recovery must only touch OS integration, never load/play/stop the player.
abstract interface class SystemMediaDiagnostics {
  SystemMediaHealth get health;
  Stream<SystemMediaHealth> get healthChanges;
  Future<void> reconnect();
  Future<void> republishLatest();
}
