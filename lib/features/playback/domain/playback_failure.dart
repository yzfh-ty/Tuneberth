/// User-facing recovery categories, independent of engine/plugin exceptions.
enum PlaybackFailureKind {
  authentication,
  network,
  permission,
  notFound,
  decoder,
  audioFocus,
  audioProcessing,
  cancelled,
  unknown,
}

/// Safe presentation data. Never store a raw engine error, path or signed URL.
final class PlaybackFailure {
  const PlaybackFailure({
    required this.kind,
    required this.title,
    required this.message,
    this.canRetry = false,
    this.requiresSettings = false,
    this.refreshCloudSource = false,
  }) : assert(!refreshCloudSource || kind == PlaybackFailureKind.network);

  final PlaybackFailureKind kind;
  final String title;
  final String message;
  final bool canRetry;
  final bool requiresSettings;

  /// Only transient cloud-media failures may refresh a temporary playback URL.
  /// Account authorization failures require user action instead.
  final bool refreshCloudSource;

  String? get actionLabel {
    if (requiresSettings) {
      return switch (kind) {
        PlaybackFailureKind.authentication => '重新授权',
        PlaybackFailureKind.permission => '检查授权',
        _ => '检查音频设置',
      };
    }
    return canRetry ? '重试' : null;
  }
}
