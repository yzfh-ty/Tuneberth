import 'dart:async';

import '../../../core/network/cloud115_content_identity.dart';
import '../../../core/network/cloud115_gateway.dart';
import '../../../core/network/open115_exception.dart';
import '../domain/media_content_verification.dart';
import '../domain/music_track.dart';

/// Owns its observations and accepted calls, never the account/gateway. Every
/// confirmation repeats the authenticated fresh-content request.
final class CloudMediaContentVerifier implements MediaContentVerifier {
  CloudMediaContentVerifier({required this._gateway});

  final Cloud115Gateway _gateway;
  final _pending = <Future<void>>{};
  bool _closed = false;
  Future<void>? _closing;

  void _check(bool Function()? isCancelled) {
    if (_closed) {
      throw const MediaContentVerificationException(
        MediaContentVerificationFailure.cancelled,
      );
    }
    final bool cancelled;
    try {
      cancelled = isCancelled?.call() ?? false;
    } catch (_) {
      throw MediaContentVerificationException(
        _closed
            ? MediaContentVerificationFailure.cancelled
            : MediaContentVerificationFailure.unavailable,
      );
    }
    if (_closed || cancelled) {
      throw const MediaContentVerificationException(
        MediaContentVerificationFailure.cancelled,
      );
    }
  }

  Future<T> _run<T>(Future<T> Function() action) {
    final completion = Completer<void>();
    _pending.add(completion.future);
    void finish() {
      _pending.remove(completion.future);
      completion.complete();
    }

    final operation = Future<T>.sync(action);
    unawaited(
      operation.then<void>(
        (_) => finish(),
        onError: (Object _, StackTrace _) => finish(),
      ),
    );
    return operation;
  }

  @override
  Future<VerifiedMediaContent> verifyTarget(
    MusicTrack selectedTarget, {
    required MediaContentFingerprint expected,
    bool Function()? isCancelled,
  }) => _run(() async {
    _check(isCancelled);
    if (selectedTarget.sourceType != MusicSourceType.cloud115 ||
        selectedTarget.restoredFrom != null ||
        selectedTarget.needsRelink ||
        selectedTarget.isTemporary) {
      throw const MediaContentVerificationException(
        MediaContentVerificationFailure.invalidTarget,
      );
    }
    try {
      final fileId = Cloud115FileContent.fileIdForTrack(selectedTarget.id);
      if (selectedTarget.sourceId.isNotEmpty &&
          selectedTarget.sourceId != fileId) {
        throw const FormatException();
      }
    } on FormatException {
      throw const MediaContentVerificationException(
        MediaContentVerificationFailure.invalidTarget,
      );
    }
    final gateway = _gateway;
    if (gateway is! Cloud115FreshContentGateway) {
      throw const MediaContentVerificationException(
        MediaContentVerificationFailure.unavailable,
      );
    }
    final freshGateway = gateway as Cloud115FreshContentGateway;
    final identity = await _fresh(freshGateway, selectedTarget.id, isCancelled);
    final fingerprint = _fingerprint(identity);
    if (fingerprint != expected) {
      throw const MediaContentVerificationException(
        MediaContentVerificationFailure.contentMismatch,
      );
    }
    _check(isCancelled);
    return VerifiedMediaContent(
      trackId: selectedTarget.id,
      fingerprint: fingerprint,
      sourceScope: identity.sourceScope,
      recheck: (cancelled) => _run(() async {
        _check(cancelled);
        if (!freshGateway.isContentIdentityCurrent(identity)) {
          throw const MediaContentVerificationException(
            MediaContentVerificationFailure.sourceChanged,
          );
        }
        final current = await _fresh(
          freshGateway,
          selectedTarget.id,
          cancelled,
        );
        _check(cancelled);
        if (!identity.hasSameAuthorityAs(current) ||
            _fingerprint(current) != fingerprint ||
            !freshGateway.isContentIdentityCurrent(identity)) {
          throw const MediaContentVerificationException(
            MediaContentVerificationFailure.sourceChanged,
          );
        }
        _check(cancelled);
      }),
    );
  });

  Future<Cloud115ContentIdentity> _fresh(
    Cloud115FreshContentGateway gateway,
    String trackId,
    bool Function()? isCancelled,
  ) async {
    _check(isCancelled);
    try {
      final identity = await gateway.fetchFreshContentIdentity(
        trackId,
        isCancelled: () => _closed || (isCancelled?.call() ?? false),
      );
      _check(isCancelled);
      if (identity.file.trackId != trackId ||
          !gateway.isContentIdentityCurrent(identity)) {
        throw const MediaContentVerificationException(
          MediaContentVerificationFailure.sourceChanged,
        );
      }
      _check(isCancelled);
      return identity;
    } on MediaContentVerificationException {
      _check(isCancelled);
      rethrow;
    } on Open115Exception catch (error) {
      _check(isCancelled);
      throw MediaContentVerificationException(
        error.kind == Open115ErrorKind.cancelled
            ? MediaContentVerificationFailure.sourceChanged
            : MediaContentVerificationFailure.unavailable,
      );
    } catch (_) {
      _check(isCancelled);
      throw const MediaContentVerificationException(
        MediaContentVerificationFailure.unavailable,
      );
    }
  }

  static MediaContentFingerprint _fingerprint(
    Cloud115ContentIdentity identity,
  ) => MediaContentFingerprint(
    sha1: identity.file.sha1,
    byteSize: identity.file.byteSize,
  );

  @override
  Future<void> close() {
    _closed = true;
    return _closing ??= () async {
      while (_pending.isNotEmpty) {
        await Future.wait(_pending.toList(growable: false));
      }
    }();
  }
}
