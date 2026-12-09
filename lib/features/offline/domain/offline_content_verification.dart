import '../../library/domain/media_content_verification.dart';
import '../../library/domain/music_track.dart';
import 'offline_download.dart';

/// A fresh, device-local observation. This is never stored in a backup or used
/// as account authority. Rechecks must obtain another complete observation.
final class OfflineContentObservation {
  OfflineContentObservation({
    required this.trackId,
    required this.fingerprint,
    required Map<String, String> sourceScope,
  }) : sourceScope = Map.unmodifiable(sourceScope) {
    final entryId = this.sourceScope['entryId'];
    final uri = Uri.tryParse(this.sourceScope['uri'] ?? '');
    if (!trackId.startsWith('offline:') ||
        entryId == null ||
        entryId.isEmpty ||
        trackId != 'offline:$entryId' ||
        this.sourceScope['trackId'] != trackId ||
        this.sourceScope['sourceType'] != MusicSourceType.offline.name ||
        !const {
          'offline-private',
          'offline-saf',
        }.contains(this.sourceScope['kind']) ||
        uri == null ||
        !const {'file', 'content'}.contains(uri.scheme) ||
        (this.sourceScope['kind'] == 'offline-private' &&
            uri.scheme != 'file') ||
        (this.sourceScope['kind'] == 'offline-saf' &&
            uri.scheme != 'content') ||
        !uri.hasAbsolutePath ||
        uri.userInfo.isNotEmpty ||
        uri.hasPort ||
        uri.hasQuery ||
        uri.hasFragment ||
        (uri.scheme == 'content' && !uri.hasAuthority)) {
      throw const MediaContentVerificationException(
        MediaContentVerificationFailure.invalidTarget,
      );
    }
    // Reuse the content-proof's strict, bounded scope validation, without
    // issuing a commit capability or retaining any filesystem reader here.
    VerifiedMediaContent(
      trackId: trackId,
      fingerprint: fingerprint,
      sourceScope: this.sourceScope,
      recheck: (_) async {},
    );
  }

  final String trackId;
  final MediaContentFingerprint fingerprint;
  final Map<String, String> sourceScope;

  Map<String, Object?> toJson() => {
    'version': 1,
    'trackId': trackId,
    'fingerprint': fingerprint.toJson(),
    'sourceScope': sourceScope,
  };

  factory OfflineContentObservation.fromJson(Object? value) {
    if (value is! Map ||
        value.length != 4 ||
        !const {
          'version',
          'trackId',
          'fingerprint',
          'sourceScope',
        }.containsAll(value.keys) ||
        value['version'] is! int ||
        value['version'] != 1 ||
        value['trackId'] is! String ||
        value['sourceScope'] is! Map) {
      throw const MediaContentVerificationException(
        MediaContentVerificationFailure.invalidTarget,
      );
    }
    final scope = value['sourceScope'] as Map;
    if (scope.keys.any((key) => key is! String) ||
        scope.values.any((item) => item is! String)) {
      throw const MediaContentVerificationException(
        MediaContentVerificationFailure.invalidTarget,
      );
    }
    return OfflineContentObservation(
      trackId: value['trackId'] as String,
      fingerprint: MediaContentFingerprint.fromJson(value['fingerprint']),
      sourceScope: Map<String, String>.from(scope),
    );
  }
}

/// Optional capability: ordinary download controls do not imply that their
/// implementations can provide a fresh content proof.
abstract interface class OfflineContentReader {
  Future<OfflineContentObservation> verifyOfflineContent(
    MusicTrack selectedTarget, {
    required MediaContentFingerprint expected,
    bool Function()? isCancelled,
  });
}

abstract interface class OfflineContentVerificationSource
    implements OfflineContentReader {
  bool canVerifyOfflineTarget(MusicTrack target);
}

bool isCompletedOfflineTarget(MusicTrack target, OfflineDownload? entry) =>
    target.isOffline &&
    !target.isTemporary &&
    !target.needsRelink &&
    entry != null &&
    entry.isComplete &&
    entry.promotion == null &&
    target.id == entry.localTrack.id &&
    target.sourceId == entry.localTrack.sourceId &&
    target.filePath == entry.localTrack.filePath &&
    target.fileSize == entry.receivedBytes &&
    target.fileSize > 0 &&
    target.sha1.toLowerCase() == entry.contentSha1 &&
    RegExp(r'^[a-f0-9]{40}$').hasMatch(entry.contentSha1);
