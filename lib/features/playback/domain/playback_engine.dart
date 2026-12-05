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
    this.occurrenceToken,
    this.position = Duration.zero,
    this.duration,
    this.errorMessage,
    this.playbackRate = 1.0,
  });

  final PlaybackStatus status;
  final String? trackId;

  /// Runtime source identity captured before asynchronous state delivery.
  /// Optional for legacy engines; never persist or derive it from a track ID.
  final Object? occurrenceToken;
  final Duration position;
  final Duration? duration;
  final String? errorMessage;

  /// Actual media-time multiplier, also used by system timeline extrapolation.
  final double playbackRate;

  PlaybackState copyWith({
    PlaybackStatus? status,
    String? trackId,
    bool clearTrackId = false,
    Object? occurrenceToken,
    bool clearOccurrenceToken = false,
    Duration? position,
    Duration? duration,
    bool clearDuration = false,
    String? errorMessage,
    bool clearErrorMessage = false,
    double? playbackRate,
  }) {
    return PlaybackState(
      status: status ?? this.status,
      trackId: clearTrackId ? null : (trackId ?? this.trackId),
      occurrenceToken: clearOccurrenceToken
          ? null
          : (occurrenceToken ?? this.occurrenceToken),
      position: position ?? this.position,
      duration: clearDuration ? null : (duration ?? this.duration),
      errorMessage: clearErrorMessage
          ? null
          : (errorMessage ?? this.errorMessage),
      playbackRate: playbackRate ?? this.playbackRate,
    );
  }
}

/// Optional capability: existing adapters/fakes need not claim rate support.
abstract interface class PlaybackRateControl {
  bool get supportsPlaybackRate;
  double get playbackRate;

  /// Completes only after the native engine confirms the applied rate.
  Future<void> setPlaybackRate(double rate);
}

abstract final class PlaybackRates {
  static const minimum = 0.5;
  static const maximum = 2.0;
  static const options = <double>[0.5, 0.75, 1, 1.25, 1.5, 1.75, 2];

  static double validate(double rate) {
    if (!rate.isFinite || rate < minimum || rate > maximum) {
      throw ArgumentError.value(rate, 'rate', 'Must be between 0.5 and 2.0');
    }
    return rate;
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
