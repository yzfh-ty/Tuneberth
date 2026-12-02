import '../../library/domain/music_track.dart';
import 'playback_engine.dart';

/// Boundary for platform media controls (Android MediaSession, Windows SMTC,
/// Linux MPRIS).
abstract interface class SystemMediaSession {
  Future<void> updateMetadata(MusicTrack? track);
  Future<void> updatePlaybackState(PlaybackState state);
  Future<void> dispose();
}

/// Safe default no-op implementation used when no native session bridge is
/// attached (e.g. headless tests or platforms without an active media bridge).
final class NoopSystemMediaSession implements SystemMediaSession {
  const NoopSystemMediaSession();

  @override
  Future<void> updateMetadata(MusicTrack? track) async {}

  @override
  Future<void> updatePlaybackState(PlaybackState state) async {}

  @override
  Future<void> dispose() async {}
}
