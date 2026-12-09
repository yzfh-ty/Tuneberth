import 'dart:async';

/// Owns partially constructed graph resources until rollback is confirmed.
/// Reader dependencies stay alive when a drain or native shutdown fails.
final class AppGraphCleanup {
  FutureOr<void> Function()? database;
  FutureOr<void> Function()? client;
  FutureOr<void> Function()? account;
  FutureOr<void> Function()? gateway;
  FutureOr<void> Function()? owner;
  FutureOr<void> Function()? library;
  FutureOr<void> Function()? downloads;
  FutureOr<void> Function()? offlineDirectory;
  FutureOr<void> Function()? androidOfflineDirectory;
  FutureOr<void> Function()? saf;
  FutureOr<void> Function()? engine;
  FutureOr<void> Function()? nativeAudio;
  FutureOr<void> Function()? equalizer;
  FutureOr<void> Function()? replayGain;
  FutureOr<void> Function()? crossfade;
  FutureOr<void> Function()? playback;
  bool Function()? playbackDrainConfirmed;
  FutureOr<void> Function()? mediaSession;
  FutureOr<void> Function()? audioInbox;
  FutureOr<void> Function()? mediaVerification;
  final _released = <FutureOr<void> Function()>{};
  Future<void>? _closing;

  Future<void> close() {
    final existing = _closing;
    if (existing != null) return existing;
    final completion = Completer<void>();
    _closing = completion.future;
    unawaited(() async {
      try {
        await _close();
        completion.complete();
      } catch (error, stack) {
        _closing = null;
        completion.completeError(error, stack);
      }
    }());
    return completion.future;
  }

  Future<void> _close() async {
    // Verification can still be reading SAF or awaiting an Owner response.
    // Revoke and drain it before closing any borrowed source connection.
    await _releaseGroup([mediaVerification]);
    // Accepted imports and catalog writers can still issue playback controls.
    // They must drain before any native player dependency is revoked.
    await _releaseGroup([
      audioInbox,
      downloads,
      androidOfflineDirectory,
      library,
    ]);
    Object? mediaFailure;
    StackTrace? mediaFailureStack;
    try {
      await _releaseGroup([playback]);
    } catch (error, stack) {
      if (!(playbackDrainConfirmed?.call() ?? false)) rethrow;
      mediaFailure = error;
      mediaFailureStack = stack;
    }
    await _releaseGroup([crossfade, equalizer, replayGain]);
    // A known final OS clear failure must not prevent native retirement.
    // A failed native deck still keeps its settings/reader owners.
    await _releaseGroup([mediaSession, engine, nativeAudio]);
    if (mediaFailure != null) {
      Error.throwWithStackTrace(mediaFailure, mediaFailureStack!);
    }
    // SAF disposal closes descriptors; gateway/Owner/DB disposal revokes data
    // needed by accepted readers and writers. Never cross this boundary until
    // all producers and native decks have actually acknowledged retirement.
    await _releaseGroup([
      offlineDirectory,
      saf,
      gateway,
      account,
      client,
      owner,
      database,
    ]);
  }

  Future<void> _releaseGroup(List<FutureOr<void> Function()?> releases) async {
    Object? failure;
    StackTrace? failureStack;
    for (final release in releases) {
      if (release == null || _released.contains(release)) continue;
      try {
        await Future<void>.sync(release);
        _released.add(release);
      } catch (error, stack) {
        failure ??= error;
        failureStack ??= stack;
      }
    }
    if (failure != null) Error.throwWithStackTrace(failure, failureStack!);
  }
}
