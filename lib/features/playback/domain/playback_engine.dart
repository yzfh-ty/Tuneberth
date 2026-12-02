import 'playback_source.dart';

enum PlaybackStatus { idle, loading, playing, paused, completed, error }

final class AudioOutputDeviceInfo {
  const AudioOutputDeviceInfo({required this.id, required this.label});

  final String id;
  final String label;
}

final class PlaybackState {
  const PlaybackState({
    required this.status,
    this.trackId,
    this.position = Duration.zero,
    this.duration,
    this.errorMessage,
  });

  final PlaybackStatus status;
  final String? trackId;
  final Duration position;
  final Duration? duration;
  final String? errorMessage;

  PlaybackState copyWith({
    PlaybackStatus? status,
    String? trackId,
    bool clearTrackId = false,
    Duration? position,
    Duration? duration,
    bool clearDuration = false,
    String? errorMessage,
    bool clearErrorMessage = false,
  }) {
    return PlaybackState(
      status: status ?? this.status,
      trackId: clearTrackId ? null : (trackId ?? this.trackId),
      position: position ?? this.position,
      duration: clearDuration ? null : (duration ?? this.duration),
      errorMessage: clearErrorMessage
          ? null
          : (errorMessage ?? this.errorMessage),
    );
  }
}

/// Implemented separately by platform playback adapters.
abstract interface class PlaybackEngine {
  Stream<PlaybackState> get states;
  Future<void> load(PlaybackSource source, {Duration position = Duration.zero});
  Future<void> play();
  Future<void> pause();
  Future<void> seek(Duration position);
  Future<void> stop();
  Future<void> setVolume(double volume);
  Future<void> setMuted(bool muted);
  Future<List<AudioOutputDeviceInfo>> listAudioDevices();
  Future<void> setAudioDevice(String deviceId);
  Future<void> dispose();
}
