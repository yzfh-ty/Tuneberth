import 'dart:async';
import 'dart:io';

import '../../offline/domain/offline_content_verification.dart';
import '../domain/media_content_verification.dart';
import '../domain/music_track.dart';

/// Borrows this graph's current download owner. The getter permits activation
/// to install its already prepared manager without capturing another graph.
final class OfflineMediaContentVerifier
    implements MediaContentVerifier, MediaContentTargetAvailability {
  OfflineMediaContentVerifier({required this.source});

  final OfflineContentVerificationSource? Function() source;
  final _accepted = <Future<void>>{};
  bool _closed = false;
  Future<void>? _closing;

  @override
  bool isTargetAvailable(MusicTrack target) =>
      !_closed && (source()?.canVerifyOfflineTarget(target) ?? false);

  void _check(bool Function()? isCancelled) {
    if (_closed) {
      throw const MediaContentVerificationException(
        MediaContentVerificationFailure.cancelled,
      );
    }
    final bool requested;
    try {
      requested = isCancelled?.call() ?? false;
    } catch (_) {
      throw MediaContentVerificationException(
        _closed
            ? MediaContentVerificationFailure.cancelled
            : MediaContentVerificationFailure.unavailable,
      );
    }
    if (_closed || requested) {
      throw const MediaContentVerificationException(
        MediaContentVerificationFailure.cancelled,
      );
    }
  }

  Future<OfflineContentObservation> _observe(
    OfflineContentVerificationSource owner,
    MusicTrack track,
    MediaContentFingerprint expected,
    bool Function()? isCancelled,
  ) async {
    _check(isCancelled);
    final settled = Completer<void>();
    _accepted.add(settled.future);
    try {
      final observation = await owner.verifyOfflineContent(
        track,
        expected: expected,
        isCancelled: () => _closed || (isCancelled?.call() ?? false),
      );
      _check(isCancelled);
      final location = Uri.tryParse(track.filePath);
      final expectedUri = location?.isScheme('content') == true
          ? location!.toString()
          : File(track.filePath).uri.toString();
      if (!identical(source(), owner) ||
          observation.trackId != track.id ||
          observation.fingerprint != expected ||
          observation.sourceScope['uri'] != expectedUri ||
          (track.sourceId.isNotEmpty &&
              observation.sourceScope['sourceId'] != track.sourceId)) {
        throw const MediaContentVerificationException(
          MediaContentVerificationFailure.sourceChanged,
        );
      }
      return observation;
    } on MediaContentVerificationException {
      _check(isCancelled);
      rethrow;
    } catch (_) {
      _check(isCancelled);
      throw const MediaContentVerificationException(
        MediaContentVerificationFailure.unavailable,
      );
    } finally {
      _accepted.remove(settled.future);
      settled.complete();
    }
  }

  @override
  Future<VerifiedMediaContent> verifyTarget(
    MusicTrack selectedTarget, {
    required MediaContentFingerprint expected,
    bool Function()? isCancelled,
  }) async {
    _check(isCancelled);
    final owner = source();
    if (owner == null) {
      throw const MediaContentVerificationException(
        MediaContentVerificationFailure.unavailable,
      );
    }
    if (!owner.canVerifyOfflineTarget(selectedTarget)) {
      throw const MediaContentVerificationException(
        MediaContentVerificationFailure.invalidTarget,
      );
    }
    final observed = await _observe(
      owner,
      selectedTarget,
      expected,
      isCancelled,
    );
    return VerifiedMediaContent(
      trackId: selectedTarget.id,
      fingerprint: expected,
      sourceScope: observed.sourceScope,
      recheck: (cancelled) async {
        _check(cancelled);
        if (!identical(source(), owner)) {
          throw const MediaContentVerificationException(
            MediaContentVerificationFailure.sourceChanged,
          );
        }
        final current = await _observe(
          owner,
          selectedTarget,
          expected,
          cancelled,
        );
        if (current.sourceScope.length != observed.sourceScope.length ||
            observed.sourceScope.entries.any(
              (entry) => current.sourceScope[entry.key] != entry.value,
            )) {
          throw const MediaContentVerificationException(
            MediaContentVerificationFailure.sourceChanged,
          );
        }
      },
    );
  }

  @override
  Future<void> close() {
    _closed = true;
    return _closing ??= Future.wait(_accepted.toList()).then<void>((_) {});
  }
}
