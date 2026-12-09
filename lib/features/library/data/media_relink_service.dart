import 'dart:async';

import '../../../core/storage/music_database.dart';
import '../domain/library_catalog_snapshot.dart';
import '../domain/media_content_verification.dart';
import '../domain/music_track.dart';

/// A reviewable match between a missing restored identity and a current source.
/// The verification observation is deliberately private and cannot be encoded.
final class MediaRelinkPreview {
  const MediaRelinkPreview._({
    required this.missingTrack,
    required this.selectedTarget,
    required this.fingerprint,
    required this.catalogRevision,
  });

  final MusicTrack missingTrack;
  final MusicTrack selectedTarget;
  final MediaContentFingerprint fingerprint;
  final int catalogRevision;
}

final class MediaRelinkException implements Exception {
  const MediaRelinkException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// Previews and commits content-verified media links. Only previews issued by
/// this service can be committed, they are single-use, and confirmation always
/// performs a second fresh source check before the SQLite transaction.
final class MediaRelinkService {
  MediaRelinkService({required this.database, required this.verifier});

  final MusicDatabase database;
  final MediaContentVerifier verifier;
  final Expando<_IssuedMediaRelink> _issued = Expando<_IssuedMediaRelink>();
  final Set<_IssuedMediaRelink> _open = {};
  bool _closed = false;

  bool isTargetAvailable(MusicTrack target) {
    if (_closed) return false;
    final current = verifier;
    return current is MediaContentTargetAvailability
        ? (current as MediaContentTargetAvailability).isTargetAvailable(target)
        : target.sourceType != MusicSourceType.offline;
  }

  Future<MediaRelinkPreview> prepare(
    MusicTrack missingTrack,
    MusicTrack selectedTarget, {
    bool Function()? isCancelled,
  }) async {
    _checkOpen(isCancelled);
    final snapshot = await database.getCatalogSnapshot();
    _checkOpen(isCancelled);
    final currentMissing = _trackById(snapshot, missingTrack.id);
    final currentTarget = _trackById(snapshot, selectedTarget.id);
    if (currentMissing == null ||
        currentTarget == null ||
        !_isExpectedMissingTrack(currentMissing, missingTrack) ||
        !_isSelectedTarget(currentTarget, selectedTarget)) {
      throw const MediaRelinkException('曲库已发生变化，请刷新后重新选择歌曲');
    }

    final fingerprint = _fingerprint(currentMissing);
    if (currentTarget.fileSize != fingerprint.byteSize ||
        currentTarget.sha1.toLowerCase() != fingerprint.sha1) {
      throw const MediaContentVerificationException(
        MediaContentVerificationFailure.contentMismatch,
      );
    }

    final observation = await verifier.verifyTarget(
      currentTarget,
      expected: fingerprint,
      isCancelled: isCancelled,
    );
    try {
      _checkOpen(isCancelled);
      final after = await database.getCatalogSnapshot();
      _checkOpen(isCancelled);
      final afterMissing = _trackById(after, currentMissing.id);
      final afterTarget = _trackById(after, currentTarget.id);
      if (after.revision != snapshot.revision ||
          afterMissing == null ||
          afterTarget == null ||
          !_isExpectedMissingTrack(afterMissing, currentMissing) ||
          !_isSelectedTarget(afterTarget, currentTarget)) {
        throw const MediaRelinkException('曲库已发生变化，请重新核对后再关联');
      }
      final preview = MediaRelinkPreview._(
        missingTrack: currentMissing,
        selectedTarget: currentTarget,
        fingerprint: fingerprint,
        catalogRevision: snapshot.revision,
      );
      final issued = _IssuedMediaRelink(observation);
      _issued[preview] = issued;
      _open.add(issued);
      return preview;
    } catch (_) {
      await observation.close();
      rethrow;
    }
  }

  Future<void> commit(
    MediaRelinkPreview preview, {
    bool Function()? isCancelled,
  }) async {
    _checkOpen(isCancelled);
    final issued = _issued[preview];
    if (issued == null || issued.claimed || !_open.contains(issued)) {
      throw const MediaRelinkException('重新关联预览已失效，请重新核对曲目');
    }
    issued.claimed = true;
    try {
      _checkOpen(isCancelled);
      await issued.observation.ensureCurrent(isCancelled: isCancelled);
      _checkOpen(isCancelled);
      await database.commitRestoredMediaRelink(
        expectedCatalogRevision: preview.catalogRevision,
        missingTrack: preview.missingTrack,
        selectedTarget: preview.selectedTarget,
      );
    } finally {
      _open.remove(issued);
      await issued.observation.close();
    }
  }

  Future<void> cancel(MediaRelinkPreview preview) async {
    final issued = _issued[preview];
    if (issued == null || !_open.remove(issued)) return;
    issued.claimed = true;
    await issued.observation.close();
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    final open = _open.toList(growable: false);
    _open.clear();
    await Future.wait([for (final item in open) item.observation.close()]);
  }

  static MusicTrack? _trackById(LibraryCatalogSnapshot snapshot, String id) =>
      snapshot.tracks.where((track) => track.id == id).firstOrNull;

  static bool _isExpectedMissingTrack(
    MusicTrack current,
    MusicTrack expected,
  ) =>
      current.id == expected.id &&
      current.sourceType == MusicSourceType.unresolved &&
      current.restoredFrom != null &&
      current.restoredFrom == expected.restoredFrom &&
      current.sha1.toLowerCase() == expected.sha1.toLowerCase() &&
      current.fileSize == expected.fileSize;

  static bool _isSelectedTarget(MusicTrack current, MusicTrack expected) =>
      current.id == expected.id &&
      !current.needsRelink &&
      !current.isTemporary &&
      (current.sourceType == MusicSourceType.local ||
          current.sourceType == MusicSourceType.cloud115 ||
          (current.sourceType == MusicSourceType.offline &&
              current.id.startsWith('offline:'))) &&
      current.sourceType == expected.sourceType &&
      current.sourceId == expected.sourceId &&
      current.filePath == expected.filePath &&
      current.sha1.toLowerCase() == expected.sha1.toLowerCase() &&
      current.fileSize == expected.fileSize &&
      current.modifiedAt == expected.modifiedAt &&
      current.fileModifiedMicros == expected.fileModifiedMicros &&
      current.pickCode == expected.pickCode &&
      current.parentId == expected.parentId;

  static MediaContentFingerprint _fingerprint(MusicTrack track) {
    try {
      if (!track.needsRelink || track.restoredFrom == null) {
        throw const FormatException();
      }
      return MediaContentFingerprint.fromTrack(track);
    } on Object {
      throw const MediaRelinkException('原备份未包含可用于核对的完整歌曲指纹');
    }
  }

  void _checkOpen(bool Function()? isCancelled) {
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
}

final class _IssuedMediaRelink {
  _IssuedMediaRelink(this.observation);

  final VerifiedMediaContent observation;
  bool claimed = false;
}
