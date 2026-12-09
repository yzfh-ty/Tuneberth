import 'dart:async';

import '../domain/media_content_verification.dart';
import '../domain/music_track.dart';

/// One graph's content-verification admission and drain. Source adapters own
/// their verification work, while their account/SAF connections remain borrowed.
/// A later maintenance attempt needs a new verification environment; retirement
/// never reopens this graph or promotes its observations into durable grants.
final class MediaRelinkContentVerifier
    implements MediaContentVerifier, MediaContentTargetAvailability {
  MediaRelinkContentVerifier({
    required this._local,
    this._saf,
    this._cloud,
    this._offline,
    this._requireAdmission,
  });

  final MediaContentVerifier _local;
  final MediaContentVerifier? _saf;
  final MediaContentVerifier? _cloud;
  final MediaContentVerifier? _offline;
  final void Function()? _requireAdmission;
  final _accepted = <Future<void>>{};
  bool _accepting = true;
  Future<void>? _closing;

  void _check(bool Function()? isCancelled) {
    try {
      if (!_accepting) {
        throw const MediaContentVerificationException(
          MediaContentVerificationFailure.cancelled,
        );
      }
      final cancelled = isCancelled?.call() ?? false;
      if (!_accepting || cancelled) {
        throw const MediaContentVerificationException(
          MediaContentVerificationFailure.cancelled,
        );
      }
      _requireAdmission?.call();
      if (!_accepting) {
        throw const MediaContentVerificationException(
          MediaContentVerificationFailure.cancelled,
        );
      }
    } on MediaContentVerificationException {
      rethrow;
    } catch (_) {
      throw const MediaContentVerificationException(
        MediaContentVerificationFailure.cancelled,
      );
    }
  }

  bool _cancelled(bool Function()? isCancelled) {
    try {
      _check(isCancelled);
      return false;
    } catch (_) {
      return true;
    }
  }

  MediaContentVerifier _adapter(MusicTrack track) {
    if (track.id.isEmpty ||
        track.isTemporary ||
        track.needsRelink ||
        track.restoredFrom != null) {
      throw const MediaContentVerificationException(
        MediaContentVerificationFailure.invalidTarget,
      );
    }
    final MediaContentVerifier? adapter;
    switch (track.sourceType) {
      case MusicSourceType.local:
        adapter = Uri.tryParse(track.filePath)?.scheme == 'content'
            ? _saf
            : _local;
      case MusicSourceType.cloud115:
        adapter = _cloud;
      case MusicSourceType.offline:
        if (!track.id.startsWith('offline:')) {
          throw const MediaContentVerificationException(
            MediaContentVerificationFailure.invalidTarget,
          );
        }
        adapter = _offline;
      case MusicSourceType.unresolved:
        throw const MediaContentVerificationException(
          MediaContentVerificationFailure.invalidTarget,
        );
    }
    if (adapter == null) {
      throw const MediaContentVerificationException(
        MediaContentVerificationFailure.unavailable,
      );
    }
    return adapter;
  }

  @override
  bool isTargetAvailable(MusicTrack target) {
    if (!_accepting) return false;
    try {
      final adapter = _adapter(target);
      return adapter is MediaContentTargetAvailability
          ? (adapter as MediaContentTargetAvailability).isTargetAvailable(
              target,
            )
          : target.sourceType != MusicSourceType.offline;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<VerifiedMediaContent> verifyTarget(
    MusicTrack selectedTarget, {
    required MediaContentFingerprint expected,
    bool Function()? isCancelled,
  }) {
    try {
      _check(isCancelled);
      final adapter = _adapter(selectedTarget);
      // Register before the adapter can synchronously reenter retirement.
      return _trackAccepted(
        () => _verify(adapter, selectedTarget, expected, isCancelled),
      );
    } on MediaContentVerificationException catch (error, stack) {
      return Future.error(error, stack);
    } catch (_, stack) {
      return Future.error(
        const MediaContentVerificationException(
          MediaContentVerificationFailure.unavailable,
        ),
        stack,
      );
    }
  }

  Future<T> _trackAccepted<T>(Future<T> Function() action) {
    final completion = Completer<void>();
    _accepted.add(completion.future);
    return Future<T>.sync(action).whenComplete(() {
      _accepted.remove(completion.future);
      completion.complete();
    });
  }

  Future<VerifiedMediaContent> _verify(
    MediaContentVerifier adapter,
    MusicTrack target,
    MediaContentFingerprint expected,
    bool Function()? isCancelled,
  ) async {
    VerifiedMediaContent? observation;
    try {
      observation = await adapter.verifyTarget(
        target,
        expected: expected,
        isCancelled: () => _cancelled(isCancelled),
      );
      _check(isCancelled);
      if (observation.trackId != target.id ||
          observation.fingerprint != expected) {
        throw const MediaContentVerificationException(
          MediaContentVerificationFailure.sourceChanged,
        );
      }
      final issued = observation;
      return VerifiedMediaContent(
        trackId: issued.trackId,
        fingerprint: issued.fingerprint,
        sourceScope: issued.sourceScope,
        recheck: (cancelled) {
          _check(cancelled);
          return _trackAccepted(() async {
            await issued.ensureCurrent(
              isCancelled: () => _cancelled(cancelled),
            );
            _check(cancelled);
          });
        },
      );
    } on MediaContentVerificationException {
      await observation?.close();
      _check(isCancelled);
      rethrow;
    } catch (_) {
      await observation?.close();
      _check(isCancelled);
      throw const MediaContentVerificationException(
        MediaContentVerificationFailure.unavailable,
      );
    }
  }

  /// Fence synchronously before graph/account/native callbacks can reenter.
  void beginRetirement() => _accepting = false;

  @override
  Future<void> close() {
    beginRetirement();
    final existing = _closing;
    if (existing != null) return existing;
    final completion = Completer<void>();
    _closing = completion.future;
    unawaited(() async {
      try {
        await Future.wait([
          for (final adapter in <MediaContentVerifier>{
            _local,
            ?_saf,
            ?_cloud,
            ?_offline,
          })
            Future<void>.sync(adapter.close),
          ..._accepted,
        ]);
        completion.complete();
      } catch (error, stack) {
        // Keep admission closed, but permit exact resource-release retries.
        _closing = null;
        completion.completeError(
          error is MediaContentVerificationException
              ? error
              : const MediaContentVerificationException(
                  MediaContentVerificationFailure.unavailable,
                ),
          stack,
        );
      }
    }());
    return completion.future;
  }
}
