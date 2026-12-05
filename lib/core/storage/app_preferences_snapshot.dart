import 'package:flutter/material.dart';

import '../../features/playback/domain/crossfade_control.dart';
import '../../features/playback/domain/equalizer_settings.dart';
import '../../features/playback/domain/playback_session_snapshot.dart';
import '../../features/playback/domain/replay_gain_settings.dart';

/// Portable logical settings, not a dump of platform storage.
///
/// Credentials, account configuration, device paths, grants, download state and
/// output-device IDs belong to their owners and are absent. Restoring a session
/// must validate its sources and remain paused. This snapshot by itself is not
/// an atomic database/settings backup.
final class AppPreferencesSnapshot {
  AppPreferencesSnapshot({
    required this.themeMode,
    required this.volume,
    required this.muted,
    required this.playbackMode,
    required this.playbackRate,
    required this.equalizer,
    required this.replayGain,
    required this.crossfade,
    required Map<String, int> lyricOffsetsMs,
    required this.playbackSession,
  }) : lyricOffsetsMs = Map.unmodifiable(lyricOffsetsMs);

  final ThemeMode themeMode;
  final double volume;
  final bool muted;
  final String playbackMode;
  final double playbackRate;
  final EqualizerSettings equalizer;
  final ReplayGainSettings replayGain;
  final CrossfadeSettings crossfade;
  final Map<String, int> lyricOffsetsMs;
  final PlaybackSessionSnapshot? playbackSession;
}
