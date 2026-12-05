import 'package:flutter/material.dart';

import '../domain/playback_failure.dart';

/// Keeps the recovery action beside the track that failed to play.
class PlaybackFailureNotice extends StatelessWidget {
  const PlaybackFailureNotice({
    super.key,
    required this.failure,
    required this.onRetry,
    this.onManageSources,
    this.onSkip,
  });

  final PlaybackFailure failure;
  final VoidCallback onRetry;
  final VoidCallback? onManageSources;
  final VoidCallback? onSkip;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Semantics(
      liveRegion: true,
      child: Column(
        key: const ValueKey('playback-failure-notice'),
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(
                Icons.error_outline,
                size: 20,
                color: theme.colorScheme.error,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(failure.title, style: theme.textTheme.titleSmall),
                    const SizedBox(height: 4),
                    Text(failure.message, style: theme.textTheme.bodySmall),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Wrap(
            spacing: 8,
            children: [
              if (failure.requiresSettings && onManageSources != null)
                TextButton.icon(
                  key: const ValueKey('playback-failure-settings'),
                  onPressed: onManageSources,
                  icon: const Icon(Icons.settings_outlined, size: 18),
                  label: Text(failure.actionLabel ?? '打开设置'),
                ),
              if (failure.canRetry)
                TextButton.icon(
                  key: const ValueKey('playback-failure-retry'),
                  onPressed: onRetry,
                  icon: const Icon(Icons.refresh, size: 18),
                  label: const Text('重试播放'),
                ),
              if (onSkip != null)
                TextButton.icon(
                  key: const ValueKey('playback-failure-skip'),
                  onPressed: onSkip,
                  icon: const Icon(Icons.skip_next_rounded, size: 18),
                  label: const Text('跳过此曲'),
                ),
            ],
          ),
        ],
      ),
    );
  }
}
