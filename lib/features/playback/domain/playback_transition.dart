import 'playback_source.dart';

/// One playback occurrence, independent of repeated track IDs and media URIs.
/// Tokens are runtime identities and must never be persisted.
final class PlaybackOccurrence {
  PlaybackOccurrence({required this.trackId, Object? token})
    : token = token ?? Object();

  final Object token;
  final String trackId;
}

enum SuccessorTransitionStrategy { nativeQueue, crossfade }

final class SuccessorPlan {
  const SuccessorPlan({
    required this.planToken,
    required this.fromOccurrence,
    required this.toOccurrence,
    required this.source,
    this.strategy = SuccessorTransitionStrategy.nativeQueue,
    this.crossfadeDuration = Duration.zero,
  });

  final Object planToken;
  final PlaybackOccurrence fromOccurrence;
  final PlaybackOccurrence toOccurrence;
  final PlaybackSource source;
  final SuccessorTransitionStrategy strategy;
  final Duration crossfadeDuration;
}

enum SuccessorPreparationLevel { sourceResolved, nativeQueued, decoderReady }

final class PreparedSuccessor {
  const PreparedSuccessor({required this.planToken, required this.level});

  final Object planToken;
  final SuccessorPreparationLevel level;
}

/// Native queue support is deliberately separate from verified gapless audio.
final class SuccessorCapability {
  const SuccessorCapability({
    required this.nativeAvailable,
    this.gaplessVerified = false,
    this.supportsHttpSources = false,
    this.supportsFileDescriptors = false,
    this.supportsContentUris = false,
    this.unavailableReason,
  });

  static const unsupported = SuccessorCapability(nativeAvailable: false);

  final bool nativeAvailable;
  final bool gaplessVerified;
  final bool supportsHttpSources;
  final bool supportsFileDescriptors;
  final bool supportsContentUris;
  final String? unavailableReason;

  bool supportsSource(PlaybackSource source) {
    if (!nativeAvailable) return false;
    if (source.uri.isScheme('http') || source.uri.isScheme('https')) {
      // The HTTP adapter owns headers, expiry and per-occurrence transport.
      return supportsHttpSources;
    }
    if (source.headers.isNotEmpty || source.expiresAt != null) return false;
    return source.uri.isScheme('file') ||
        (supportsFileDescriptors && source.uri.isScheme('fd')) ||
        (supportsContentUris && source.uri.isScheme('content'));
  }
}

enum PlaybackTransitionReason { nativeIdentityCommit, crossfadeIdentityCommit }

/// Commits native source identity, not an assertion that samples are audible.
/// The first confirmed playing state determines playback counts/timeline.
final class PlaybackTransition {
  const PlaybackTransition({
    required this.planToken,
    required this.fromOccurrence,
    required this.toOccurrence,
    required this.incomingPosition,
    required this.outgoingFinalPosition,
    this.reason = PlaybackTransitionReason.nativeIdentityCommit,
  });

  final Object planToken;
  final PlaybackOccurrence fromOccurrence;
  final PlaybackOccurrence toOccurrence;
  final Duration incomingPosition;
  final Duration outgoingFinalPosition;

  /// At a crossfade identity commit this is a snapshot; the outgoing tail has
  /// its own final history event after playback actually ends.
  Duration get outgoingPositionAtCommit => outgoingFinalPosition;
  final PlaybackTransitionReason reason;
}

/// Optional: unsupported engines and wrappers must not claim this capability.
abstract interface class SuccessorPlaybackControl {
  SuccessorCapability get successorCapability;
  PlaybackOccurrence? get currentOccurrence;

  /// Identity commits must be delivered synchronously before incoming states.
  Stream<PlaybackTransition> get transitions;
  Future<PreparedSuccessor> prepareNext(SuccessorPlan plan);

  /// Invalidates the matching token synchronously, before native cleanup waits.
  /// Omitting the token cancels the current candidate.
  Future<void> cancelPreparedNext([Object? planToken]);
}

/// A retired occurrence has no remaining native readers, including prefetch.
/// A logical transition or optimistic playlist edit does not prove retirement.
/// Borrowed resource owners may release descriptors only on this event or an
/// independently confirmed full unload/stop/disposal boundary.
abstract interface class NativeSourceLifetimeControl {
  Stream<PlaybackOccurrence> get retiredOccurrences;
}
