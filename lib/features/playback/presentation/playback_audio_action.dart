import 'package:flutter/material.dart';

import 'playback_coordinator.dart';

/// Shared by the bar and sheet: void controls always consume their Future,
/// while native failures and preference-only failures remain distinct.
Future<void> runPlaybackAudioAction(
  BuildContext context,
  PlaybackCoordinator playback,
  Future<void> Function() action,
) async {
  try {
    await action();
  } catch (error) {
    if (!context.mounted) return;
    final saveFailed = error is PlaybackAudioSettingsSaveException;
    final messenger = ScaffoldMessenger.maybeOf(context);
    messenger
      ?..clearSnackBars()
      ..showSnackBar(
        SnackBar(
          content: Text(saveFailed ? error.message : '音量或静音状态未能调整，请重试。'),
          action: saveFailed
              ? SnackBarAction(
                  label: '重试保存',
                  onPressed: () => runPlaybackAudioAction(
                    context,
                    playback,
                    playback.retryAudioSettingsSave,
                  ),
                )
              : null,
        ),
      );
  }
}
