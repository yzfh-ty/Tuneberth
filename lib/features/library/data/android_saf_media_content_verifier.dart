import 'dart:async';
import 'dart:convert';

import '../domain/media_content_verification.dart';
import '../domain/music_track.dart';
import 'android_saf_library.dart';

/// Borrows the shared SAF adapter. Every observation and recheck reopens and
/// completely hashes the document under a freshly proven persistent grant.
final class AndroidSafMediaContentVerifier implements MediaContentVerifier {
  AndroidSafMediaContentVerifier({required this._library});

  final AndroidSafLibrary _library;
  final _active = <String, Future<void>>{};
  bool _closed = false;
  Future<void>? _closing;
  int _sequence = 0;

  @override
  Future<VerifiedMediaContent> verifyTarget(
    MusicTrack selectedTarget, {
    required MediaContentFingerprint expected,
    bool Function()? isCancelled,
  }) async {
    _checkCancelled(isCancelled);
    final uri = Uri.tryParse(selectedTarget.filePath);
    if (selectedTarget.sourceType != MusicSourceType.local ||
        selectedTarget.needsRelink ||
        selectedTarget.isTemporary ||
        selectedTarget.id.isEmpty ||
        selectedTarget.id.length > 512 ||
        utf8.decode(utf8.encode(selectedTarget.id)) != selectedTarget.id ||
        uri == null ||
        uri.scheme != 'content' ||
        uri.authority.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment ||
        uri.path.isEmpty) {
      throw const MediaContentVerificationException(
        MediaContentVerificationFailure.invalidTarget,
      );
    }
    final observation = await _fresh(uri, expected, isCancelled);
    _checkCancelled(isCancelled);
    final scope = {'kind': 'android-saf', ...observation.sourceScope};
    return VerifiedMediaContent(
      trackId: selectedTarget.id,
      fingerprint: expected,
      sourceScope: scope,
      recheck: (cancelled) async {
        _checkCancelled(cancelled);
        try {
          final current = await _fresh(uri, expected, cancelled);
          _checkCancelled(cancelled);
          final currentScope = {'kind': 'android-saf', ...current.sourceScope};
          if (scope.length != currentScope.length ||
              scope.entries.any(
                (entry) => currentScope[entry.key] != entry.value,
              )) {
            throw const MediaContentVerificationException(
              MediaContentVerificationFailure.sourceChanged,
            );
          }
        } on MediaContentVerificationException catch (error) {
          _checkCancelled(cancelled);
          if (error.failure ==
                  MediaContentVerificationFailure.contentMismatch ||
              error.failure == MediaContentVerificationFailure.invalidTarget) {
            throw const MediaContentVerificationException(
              MediaContentVerificationFailure.sourceChanged,
            );
          }
          rethrow;
        }
      },
    );
  }

  Future<AndroidSafDocumentContent> _fresh(
    Uri uri,
    MediaContentFingerprint expected,
    bool Function()? isCancelled,
  ) async {
    _checkCancelled(isCancelled);
    final id =
        'content-${DateTime.now().microsecondsSinceEpoch}-${_sequence++}';
    final operation = _library.verifyDocumentContent(
      uri,
      expectedSha1: expected.sha1,
      expectedByteSize: expected.byteSize,
      verificationId: id,
      isCancelled: () => _isCancelled(isCancelled),
    );
    final drain = _library.waitForDocumentVerification(id);
    _active[id] = drain;
    unawaited(
      drain.then<void>((_) {
        if (identical(_active[id], drain)) _active.remove(id);
      }),
    );
    try {
      final value = await operation;
      _checkCancelled(isCancelled);
      if (value.sha1 != expected.sha1 || value.byteSize != expected.byteSize) {
        throw const MediaContentVerificationException(
          MediaContentVerificationFailure.contentMismatch,
        );
      }
      return value;
    } on AndroidSafException catch (error) {
      _checkCancelled(isCancelled);
      throw MediaContentVerificationException(switch (error.code) {
        'VERIFY_CANCELLED' ||
        'READ_CANCELLED' ||
        'SCAN_CANCELLED' => MediaContentVerificationFailure.cancelled,
        'CONTENT_MISMATCH' => MediaContentVerificationFailure.contentMismatch,
        'SOURCE_CHANGED' ||
        'GRANT_DENIED' => MediaContentVerificationFailure.sourceChanged,
        'INVALID_TARGET' ||
        'INVALID_URI' ||
        'INVALID_DOCUMENT' ||
        'INVALID_ARGUMENT' ||
        'PERSISTED_GRANT_REQUIRED' ||
        'UNSUPPORTED_DOCUMENT' ||
        'ANCESTRY_UNPROVEN' => MediaContentVerificationFailure.invalidTarget,
        _ => MediaContentVerificationFailure.unavailable,
      });
    } on MediaContentVerificationException {
      _checkCancelled(isCancelled);
      rethrow;
    } catch (_) {
      _checkCancelled(isCancelled);
      throw const MediaContentVerificationException(
        MediaContentVerificationFailure.unavailable,
      );
    }
  }

  void _checkCancelled(bool Function()? isCancelled) {
    if (_isCancelled(isCancelled)) {
      throw const MediaContentVerificationException(
        MediaContentVerificationFailure.cancelled,
      );
    }
  }

  bool _isCancelled(bool Function()? isCancelled) {
    if (_closed) return true;
    final bool requested;
    try {
      requested = isCancelled?.call() ?? false;
    } catch (_) {
      if (_closed) return true;
      throw const MediaContentVerificationException(
        MediaContentVerificationFailure.unavailable,
      );
    }
    // A caller callback may synchronously close this verifier and return false.
    return _closed || requested;
  }

  @override
  Future<void> close() {
    final existing = _closing;
    if (existing != null) return existing;
    final completion = Completer<void>();
    _closing = completion.future;
    unawaited(
      _close().then(
        completion.complete,
        onError: (Object error, StackTrace stack) {
          if (identical(_closing, completion.future)) _closing = null;
          completion.completeError(
            error is MediaContentVerificationException
                ? error
                : const MediaContentVerificationException(
                    MediaContentVerificationFailure.unavailable,
                  ),
            stack,
          );
        },
      ),
    );
    return completion.future;
  }

  Future<void> _close() async {
    // All proof rechecks consult this flag; no unbounded proof registry is
    // retained just to revoke observations owned by callers.
    _closed = true;
    final active = Map<String, Future<void>>.of(_active);
    final cancellations = [
      for (final id in active.keys) _library.cancelDocumentVerification(id),
    ];
    // Native cancel ACKs wait for real stream/cursor ownership to settle. Keep
    // a failed ACK visible instead of claiming that a sent request drained I/O.
    // On failure the uncompleted _active operations stay tracked for a retry.
    await Future.wait(cancellations);
    await Future.wait([
      for (final operation in active.values)
        operation.then<void>((_) {}, onError: (Object _, StackTrace _) {}),
    ]);
  }
}
