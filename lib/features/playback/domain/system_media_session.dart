import '../../library/domain/music_track.dart';
import 'playback_engine.dart';
import 'system_media_health.dart';

/// Commands coming from a notification, lock screen, or hardware media key.
final class SystemMediaControls {
  const SystemMediaControls({
    required this.play,
    required this.pause,
    required this.stop,
    required this.next,
    required this.previous,
    required this.seek,
    required this.skipToQueueItem,
    this.setPlaybackRate,
    this.setVolume,
    this.setLoopMode,
    this.setShuffle,
  });

  final Future<void> Function() play;
  final Future<void> Function() pause;
  final Future<void> Function() stop;
  final Future<void> Function() next;
  final Future<void> Function() previous;
  final Future<void> Function(Duration position) seek;
  final Future<void> Function(int index) skipToQueueItem;

  /// Null when the active engine cannot change rate while preserving pitch.
  final Future<void> Function(double rate)? setPlaybackRate;
  final Future<void> Function(double volume)? setVolume;
  final Future<void> Function(SystemMediaLoopMode mode)? setLoopMode;
  final Future<void> Function(bool enabled)? setShuffle;
}

enum SystemMediaLoopMode { none, track, playlist }

/// Confirmed application-level settings; volume is zero while muted.
final class SystemMediaPlaybackSettings {
  const SystemMediaPlaybackSettings({
    required this.volume,
    this.loopMode = SystemMediaLoopMode.none,
    this.shuffle = false,
    this.canSetVolume = false,
    this.canSetLoopMode = false,
    this.canSetShuffle = false,
  });

  final double volume;
  final SystemMediaLoopMode loopMode;
  final bool shuffle;
  final bool canSetVolume;
  final bool canSetLoopMode;
  final bool canSetShuffle;

  static const inactive = SystemMediaPlaybackSettings(volume: 1);
}

/// Optional settings publication keeps existing platform session contracts
/// valid while Linux receives controls unsupported by some other platforms.
abstract interface class SystemMediaSettingsPublisher {
  Future<void> updatePlaybackSettings(SystemMediaPlaybackSettings settings);
}

/// Settings dispatch snapshots the graph's controls before its first await.
abstract interface class SystemMediaSettingsControlHost {
  void bindPlaybackSettingsControls(SystemMediaControls controls);
}

abstract interface class SystemMediaControlAvailability {
  bool get systemMediaControlsAvailable;
}

/// Boundary for platform media controls (Android MediaSession, Windows SMTC,
/// Linux MPRIS).
abstract interface class SystemMediaSession {
  void bindControls(SystemMediaControls controls);
  Future<void> updateMetadata(MusicTrack? track);
  Future<void> updateQueueMetadata(List<MusicTrack> tracks, int currentIndex);
  Future<void> updatePlaybackState(
    PlaybackState state, {
    bool canGoNext = false,
    bool canGoPrevious = false,
  });
  Future<void> dispose();
}

/// Safe default no-op implementation used when no native session bridge is
/// attached (e.g. headless tests or platforms without an active media bridge).
final class NoopSystemMediaSession implements SystemMediaSession {
  const NoopSystemMediaSession();

  @override
  void bindControls(SystemMediaControls controls) {}

  @override
  Future<void> updateMetadata(MusicTrack? track) async {}

  @override
  Future<void> updateQueueMetadata(
    List<MusicTrack> tracks,
    int currentIndex,
  ) async {}

  @override
  Future<void> updatePlaybackState(
    PlaybackState state, {
    bool canGoNext = false,
    bool canGoPrevious = false,
  }) async {}

  @override
  Future<void> dispose() async {}
}

/// A failed optional integration stays visible instead of silently becoming a
/// no-op. Restart is an instruction, not a promise to repair platform setup.
final class UnavailableSystemMediaSession
    implements SystemMediaSession, SystemMediaDiagnostics {
  const UnavailableSystemMediaSession();

  static const _noop = NoopSystemMediaSession();

  @override
  SystemMediaHealth get health => const SystemMediaHealth(
    status: SystemMediaStatus.restartRequired,
    message: '系统媒体控制未能启动。请完全退出后重新打开；若仍不可用，请更新应用或检查系统支持。应用内播放仍可使用。',
  );

  @override
  Stream<SystemMediaHealth> get healthChanges => const Stream.empty();

  @override
  void bindControls(SystemMediaControls controls) =>
      _noop.bindControls(controls);

  @override
  Future<void> updateMetadata(MusicTrack? track) => _noop.updateMetadata(track);

  @override
  Future<void> updateQueueMetadata(List<MusicTrack> tracks, int currentIndex) =>
      _noop.updateQueueMetadata(tracks, currentIndex);

  @override
  Future<void> updatePlaybackState(
    PlaybackState state, {
    bool canGoNext = false,
    bool canGoPrevious = false,
  }) => _noop.updatePlaybackState(
    state,
    canGoNext: canGoNext,
    canGoPrevious: canGoPrevious,
  );

  @override
  Future<void> reconnect() async {}

  @override
  Future<void> republishLatest() async {}

  @override
  Future<void> dispose() async {}
}
