import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../domain/media_content_verification.dart';
import '../domain/music_track.dart';
import 'local_path_identity.dart';

/// Verifies one ordinary local file without scanning or trusting cached tags.
///
/// Every observation, including a proof's recheck, reads the complete expected
/// body with a fixed buffer and one extra byte to establish its exact length.
/// Canonical paths and Dart file stats detect observable changes; they are not
/// an OS file-ID lock and cannot permanently bind a mutable path after return.
final class LocalMediaContentVerifier implements MediaContentVerifier {
  final Set<Completer<void>> _active = {};
  final Set<RandomAccessFile> _unconfirmedReaders =
      Set<RandomAccessFile>.identity();
  bool _closed = false;
  Future<void>? _closing;

  @override
  Future<VerifiedMediaContent> verifyTarget(
    MusicTrack selectedTarget, {
    required MediaContentFingerprint expected,
    bool Function()? isCancelled,
  }) async {
    _checkCancelled(isCancelled);
    _validateTarget(selectedTarget);
    final observed = await _observe(selectedTarget, expected, isCancelled);
    _checkCancelled(isCancelled);
    return VerifiedMediaContent(
      trackId: selectedTarget.id,
      fingerprint: expected,
      sourceScope: observed,
      recheck: (cancelled) async {
        final Map<String, String> current;
        try {
          current = await _observe(selectedTarget, expected, cancelled);
        } on MediaContentVerificationException catch (error) {
          if (error.failure ==
                  MediaContentVerificationFailure.contentMismatch ||
              error.failure == MediaContentVerificationFailure.invalidTarget) {
            throw const MediaContentVerificationException(
              MediaContentVerificationFailure.sourceChanged,
            );
          }
          rethrow;
        }
        _checkCancelled(cancelled);
        if (!_sameScope(observed, current)) {
          throw const MediaContentVerificationException(
            MediaContentVerificationFailure.sourceChanged,
          );
        }
      },
    );
  }

  Future<Map<String, String>> _observe(
    MusicTrack track,
    MediaContentFingerprint expected,
    bool Function()? isCancelled,
  ) async {
    _checkCancelled(isCancelled);
    final completion = Completer<void>();
    _active.add(completion);
    try {
      return await _read(track, expected, isCancelled);
    } on MediaContentVerificationException {
      _checkCancelled(isCancelled);
      rethrow;
    } catch (_) {
      _checkCancelled(isCancelled);
      throw const MediaContentVerificationException(
        MediaContentVerificationFailure.unavailable,
      );
    } finally {
      _active.remove(completion);
      completion.complete();
    }
  }

  Future<Map<String, String>> _read(
    MusicTrack track,
    MediaContentFingerprint expected,
    bool Function()? isCancelled,
  ) async {
    final file = File(track.filePath);
    final before = await _sourceScope(file, track, initial: true);
    _checkCancelled(isCancelled);
    final output = _DigestSink();
    final input = sha1.startChunkedConversion(output);
    var byteCount = 0;
    final reader = await file.open(mode: FileMode.read);
    _unconfirmedReaders.add(reader);
    try {
      final buffer = Uint8List(64 * 1024);
      while (byteCount <= expected.byteSize) {
        _checkCancelled(isCancelled);
        final maximum = min(buffer.length, expected.byteSize + 1 - byteCount);
        final count = await reader.readInto(buffer, 0, maximum);
        _checkCancelled(isCancelled);
        if (count < 0 || count > maximum) {
          throw const MediaContentVerificationException(
            MediaContentVerificationFailure.unavailable,
          );
        }
        if (count == 0) break;
        byteCount += count;
        input.add(Uint8List.sublistView(buffer, 0, count));
      }
      input.close();
    } finally {
      await _closeReader(reader);
    }
    _checkCancelled(isCancelled);
    final after = await _sourceScope(file, track, initial: false);
    _checkCancelled(isCancelled);
    if (!_sameScope(before, after)) {
      throw const MediaContentVerificationException(
        MediaContentVerificationFailure.sourceChanged,
      );
    }
    if (byteCount != expected.byteSize ||
        before['byteSize'] != byteCount.toString() ||
        output.digest?.toString() != expected.sha1) {
      throw const MediaContentVerificationException(
        MediaContentVerificationFailure.contentMismatch,
      );
    }
    return before;
  }

  static void _validateTarget(MusicTrack track) {
    if (track.id.isEmpty ||
        track.isTemporary ||
        track.needsRelink ||
        track.sourceType != MusicSourceType.local ||
        track.filePath.trim().isEmpty ||
        !p.isAbsolute(track.filePath) ||
        track.filePath.contains('\u0000')) {
      throw const MediaContentVerificationException(
        MediaContentVerificationFailure.invalidTarget,
      );
    }
  }

  static Future<Map<String, String>> _sourceScope(
    File file,
    MusicTrack track, {
    required bool initial,
  }) async {
    final type = await FileSystemEntity.type(file.path, followLinks: false);
    if (type != FileSystemEntityType.file) {
      throw MediaContentVerificationException(
        !initial
            ? MediaContentVerificationFailure.sourceChanged
            : type == FileSystemEntityType.notFound
            ? MediaContentVerificationFailure.unavailable
            : MediaContentVerificationFailure.invalidTarget,
      );
    }
    final canonical = await file.resolveSymbolicLinks();
    if (!LocalPathIdentity.samePath(p.normalize(file.path), canonical)) {
      throw MediaContentVerificationException(
        initial
            ? MediaContentVerificationFailure.invalidTarget
            : MediaContentVerificationFailure.sourceChanged,
      );
    }
    final stat = await file.stat();
    if (stat.type != FileSystemEntityType.file) {
      throw const MediaContentVerificationException(
        MediaContentVerificationFailure.sourceChanged,
      );
    }
    return {
      'kind': 'local',
      'trackId': track.id,
      'sourceType': track.sourceType.name,
      if (track.sourceId.isNotEmpty) 'sourceId': track.sourceId,
      'filePath': file.path,
      'canonicalPath': LocalPathIdentity.normalize(canonical),
      'type': stat.type.toString(),
      'byteSize': stat.size.toString(),
      'modifiedMicros': stat.modified.microsecondsSinceEpoch.toString(),
      'changedMicros': stat.changed.microsecondsSinceEpoch.toString(),
      'mode': stat.mode.toString(),
      'localIdentityPinned': track.localIdentityPinned.toString(),
    };
  }

  static bool _sameScope(
    Map<String, String> first,
    Map<String, String> second,
  ) =>
      first.length == second.length &&
      first.entries.every((entry) => second[entry.key] == entry.value);

  void _checkCancelled(bool Function()? isCancelled) {
    if (_closed) {
      throw const MediaContentVerificationException(
        MediaContentVerificationFailure.cancelled,
      );
    }
    final bool cancelled;
    try {
      cancelled = isCancelled?.call() ?? false;
    } catch (_) {
      throw const MediaContentVerificationException(
        MediaContentVerificationFailure.unavailable,
      );
    }
    if (_closed || cancelled) {
      throw const MediaContentVerificationException(
        MediaContentVerificationFailure.cancelled,
      );
    }
  }

  Future<void> _closeReader(RandomAccessFile reader) async {
    await reader.close();
    // A throwing close has not confirmed that this exact handle was released.
    // Retain it for explicit verifier shutdown, including its next retry.
    _unconfirmedReaders.remove(reader);
  }

  /// Revocation is synchronous; completion waits for every bounded read and
  /// confirms every opened handle closed. Unconfirmed handles survive a
  /// failed shutdown so the next close retries those same handles.
  @override
  Future<void> close() {
    _closed = true;
    final existing = _closing;
    if (existing != null) return existing;
    final completion = Completer<void>();
    _closing = completion.future;
    unawaited(() async {
      try {
        while (_active.isNotEmpty) {
          await Future.wait(
            _active.map((item) => item.future).toList(growable: false),
          );
        }
        for (final reader in _unconfirmedReaders.toList(growable: false)) {
          try {
            await _closeReader(reader);
          } catch (_) {
            // Attempt all handles; a failed one remains owned for exact retry.
          }
        }
        if (_unconfirmedReaders.isNotEmpty) {
          throw const MediaContentVerificationException(
            MediaContentVerificationFailure.unavailable,
          );
        }
        completion.complete();
      } catch (_) {
        if (identical(_closing, completion.future)) _closing = null;
        completion.completeError(
          const MediaContentVerificationException(
            MediaContentVerificationFailure.unavailable,
          ),
        );
      }
    }());
    return completion.future;
  }
}

final class _DigestSink implements Sink<Digest> {
  Digest? digest;

  @override
  void add(Digest value) => digest = value;

  @override
  void close() {}
}
