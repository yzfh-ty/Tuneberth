import 'dart:convert';

import 'playback_engine.dart';
import 'playback_source.dart';
import 'playback_transition.dart';

/// Disabled until explicitly selected. Duration is wall-clock overlap time,
/// independent of playback rate and of either source's media-time position.
final class CrossfadeSettings {
  const CrossfadeSettings({
    this.enabled = false,
    this.duration = const Duration(seconds: 4),
  });

  final bool enabled;
  final Duration duration;

  CrossfadeSettings copyWith({bool? enabled, Duration? duration}) =>
      CrossfadeSettings(
        enabled: enabled ?? this.enabled,
        duration: duration ?? this.duration,
      );

  void validate() {
    if (duration <= Duration.zero || duration > const Duration(seconds: 12)) {
      throw ArgumentError.value(duration, 'duration', 'Must be in (0, 12s]');
    }
  }

  String encode() {
    validate();
    return jsonEncode({
      'version': 1,
      'enabled': enabled,
      'durationMicroseconds': duration.inMicroseconds,
    });
  }

  /// An incomplete, mistyped or future record never enables overlapping audio.
  static CrossfadeSettings tryDecode(String? value) {
    if (value == null || value.isEmpty || value.length > 4096) {
      return const CrossfadeSettings();
    }
    try {
      final json = jsonDecode(value);
      if (json is! Map ||
          json['version'] is! int ||
          json['version'] != 1 ||
          json['enabled'] is! bool ||
          json['durationMicroseconds'] is! int) {
        return const CrossfadeSettings();
      }
      final settings = CrossfadeSettings(
        enabled: json['enabled'] as bool,
        duration: Duration(microseconds: json['durationMicroseconds'] as int),
      );
      settings.validate();
      return settings;
    } on FormatException {
      return const CrossfadeSettings();
    } on ArgumentError {
      return const CrossfadeSettings();
    }
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is CrossfadeSettings &&
          enabled == other.enabled &&
          duration == other.duration;

  @override
  int get hashCode => Object.hash(enabled, duration);
}

/// Output availability is supplied by the host, never inferred from opening
/// two Player objects. Unverified experimental output is labelled explicitly.
/// Source support is explicit: HTTP requires an occurrence-local transport,
/// and descriptors require independently confirmed reader retirement.
final class CrossfadeCapability {
  const CrossfadeCapability({
    required this.available,
    this.outputVerified = false,
    this.supportsHttpSources = false,
    this.supportsFileDescriptors = false,
    this.unavailableReason,
  });

  static const unsupported = CrossfadeCapability(available: false);
  final bool available;
  final bool outputVerified;
  final bool supportsHttpSources;
  final bool supportsFileDescriptors;
  final String? unavailableReason;

  bool supportsSource(PlaybackSource source) {
    if (!available) return false;
    if (source.uri.isScheme('http') || source.uri.isScheme('https')) {
      return supportsHttpSources;
    }
    if (source.headers.isNotEmpty || source.expiresAt != null) return false;
    return source.uri.isScheme('file') ||
        (supportsFileDescriptors && source.uri.isScheme('fd'));
  }
}

/// A playback-history boundary, not a native-reader retirement notification.
/// A committed outgoing tail may continue after the public identity changes.
final class OutgoingPlaybackEnded {
  const OutgoingPlaybackEnded({
    required this.occurrence,
    required this.finalPosition,
    required this.completed,
  });

  final PlaybackOccurrence occurrence;
  final Duration finalPosition;
  final bool completed;
}

abstract interface class CrossfadeControl {
  CrossfadeSettings get crossfadeSettings;
  CrossfadeCapability get crossfadeCapability;
  Duration get successorPreparationLeadTime;
  Stream<OutgoingPlaybackEnded> get outgoingPlaybackEnded;
  Future<void> setCrossfadeSettings(CrossfadeSettings settings);

  /// Stops only an already committed outgoing tail and emits its last history
  /// position before a coordinator detaches listeners during orderly shutdown.
  Future<void> finishOutgoingPlayback();
}

/// Internal single-player contract. Occurrence identity is registered before
/// loadOccurrence returns its Future. A gain is linear amplitude, not the
/// player's user-volume scale. No method implies that samples were audible.
abstract interface class CrossfadeDeck
    implements
        PlaybackEngine,
        PlaybackRateControl,
        SuccessorPlaybackControl,
        NativeSourceLifetimeControl {
  PlaybackState get lastPlaybackState;
  bool get transitionGainConfirmed;
  Future<void> loadOccurrence(
    PlaybackSource source,
    PlaybackOccurrence occurrence, {
    Duration position = Duration.zero,
  });
  Future<void> setTransitionGain(double linearAmplitude);
  Future<void> initializeNativeCapabilities();
  Future<String> readAudioDeviceId();
}
