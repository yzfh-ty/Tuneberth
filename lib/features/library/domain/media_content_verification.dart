import 'dart:convert';

import 'music_track.dart';

enum MediaContentVerificationFailure {
  invalidTarget,
  contentMismatch,
  sourceChanged,
  cancelled,
  unavailable,
}

/// Safe failures never include a local path, provider URI or account secret.
final class MediaContentVerificationException implements Exception {
  const MediaContentVerificationException(this.failure);

  final MediaContentVerificationFailure failure;

  String get message => switch (failure) {
    MediaContentVerificationFailure.invalidTarget => '请选择具有完整内容信息的持久音乐来源',
    MediaContentVerificationFailure.contentMismatch => '所选歌曲的内容与原歌曲不一致',
    MediaContentVerificationFailure.sourceChanged => '音乐来源已发生变化，请重新选择并验证',
    MediaContentVerificationFailure.cancelled => '歌曲内容验证已取消',
    MediaContentVerificationFailure.unavailable => '暂时无法验证歌曲内容，请确认来源可访问后重试',
  };

  @override
  String toString() => 'MediaContentVerificationException: $message';
}

/// A complete expected audio fingerprint, never a display/default size of zero.
/// SHA-1 is the existing library/cloud identity convention, not authorization.
final class MediaContentFingerprint {
  factory MediaContentFingerprint({
    required String sha1,
    required int byteSize,
  }) {
    if (sha1.length != 40 ||
        !RegExp(r'^[0-9a-fA-F]{40}$').hasMatch(sha1) ||
        byteSize <= 0 ||
        byteSize > maximumByteSize) {
      throw const MediaContentVerificationException(
        MediaContentVerificationFailure.invalidTarget,
      );
    }
    return MediaContentFingerprint._(sha1.toLowerCase(), byteSize);
  }

  const MediaContentFingerprint._(this.sha1, this.byteSize);

  // Keep identities exact across Dart/native/Owner JSON transports.
  static const maximumByteSize = 9007199254740991;
  final String sha1;
  final int byteSize;

  factory MediaContentFingerprint.fromTrack(MusicTrack track) =>
      MediaContentFingerprint(sha1: track.sha1, byteSize: track.fileSize);

  factory MediaContentFingerprint.fromJson(Object? value) {
    if (value is! Map ||
        value.length != 2 ||
        !value.keys.toSet().containsAll({'sha1', 'byteSize'}) ||
        value['sha1'] is! String ||
        value['byteSize'] is! int) {
      throw const MediaContentVerificationException(
        MediaContentVerificationFailure.invalidTarget,
      );
    }
    return MediaContentFingerprint(
      sha1: value['sha1'] as String,
      byteSize: value['byteSize'] as int,
    );
  }

  Map<String, Object?> toJson() => {'sha1': sha1, 'byteSize': byteSize};

  @override
  bool operator ==(Object other) =>
      other is MediaContentFingerprint &&
      sha1 == other.sha1 &&
      byteSize == other.byteSize;

  @override
  int get hashCode => Object.hash(sha1, byteSize);
}

abstract interface class MediaContentVerifier {
  Future<VerifiedMediaContent> verifyTarget(
    MusicTrack selectedTarget, {
    required MediaContentFingerprint expected,
    bool Function()? isCancelled,
  });

  /// Revoke outstanding work and wait for owned readers to finish closing.
  Future<void> close();
}

/// Index availability is only candidate filtering; it never replaces the
/// verifier's complete body observation and recheck.
abstract interface class MediaContentTargetAvailability {
  bool isTargetAvailable(MusicTrack target);
}

/// An observation from one verifier, not a portable grant or a database plan.
/// Only the relink service's private attempt can turn its own observations into
/// a commit. Source scope must never be imported as current-machine authority.
final class VerifiedMediaContent {
  VerifiedMediaContent({
    required this.trackId,
    required this.fingerprint,
    required Map<String, String> sourceScope,
    required this._recheck,
  }) : sourceScope = Map.unmodifiable(sourceScope) {
    if (!_validText(trackId, 4096) ||
        this.sourceScope.isEmpty ||
        this.sourceScope.length > 32 ||
        this.sourceScope.entries.any(
          (entry) =>
              !_validText(entry.key, 128) || !_validText(entry.value, 65536),
        )) {
      throw const MediaContentVerificationException(
        MediaContentVerificationFailure.invalidTarget,
      );
    }
  }

  final String trackId;
  final MediaContentFingerprint fingerprint;
  final Map<String, String> sourceScope;
  final Future<void> Function(bool Function()? isCancelled) _recheck;
  bool _closed = false;

  /// Performs another fresh observation through the issuing verifier. This
  /// does not freeze external files or providers after the call returns.
  Future<void> ensureCurrent({bool Function()? isCancelled}) async {
    bool cancelled() {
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
      // Cancellation callbacks can synchronously close this observation.
      return _closed || requested;
    }

    void check() {
      if (cancelled()) {
        throw const MediaContentVerificationException(
          MediaContentVerificationFailure.cancelled,
        );
      }
    }

    check();
    try {
      await _recheck(cancelled);
      check();
    } on MediaContentVerificationException {
      check();
      rethrow;
    } catch (_) {
      check();
      throw const MediaContentVerificationException(
        MediaContentVerificationFailure.unavailable,
      );
    }
  }

  /// Revokes this observation immediately, including an in-flight recheck.
  Future<void> close() {
    _closed = true;
    return Future.value();
  }

  static bool _validText(String value, int maximum) =>
      value.isNotEmpty &&
      value.length <= maximum &&
      utf8.decode(utf8.encode(value)) == value;
}
