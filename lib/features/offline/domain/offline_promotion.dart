import 'offline_media_store.dart';

/// A write-ahead record for a fully verified download awaiting promotion.
///
/// This record is scoped by its containing manifest entry. It deliberately
/// contains neither a path nor any transport or account credentials. The body
/// must still be checked against [size] and [sha1] before it can be recovered.
final class OfflinePromotion {
  const OfflinePromotion({
    required this.attempt,
    required this.size,
    required this.sha1,
    this.mediaPublication,
  });

  static const maximumBytes = 16 * 1024 * 1024 * 1024;
  static final _attemptPattern = RegExp(r'^[a-f0-9]{32}$');
  static final _sha1Pattern = RegExp(r'^[a-f0-9]{40}$');

  final String attempt;
  final int size;
  final String sha1;
  final OfflineMediaPublication? mediaPublication;

  OfflinePromotion copyWith({OfflineMediaPublication? mediaPublication}) =>
      OfflinePromotion(
        attempt: attempt,
        size: size,
        sha1: sha1,
        mediaPublication: mediaPublication ?? this.mediaPublication,
      );

  Map<String, Object?> encode() => {
    'version': mediaPublication == null ? 1 : 2,
    'attempt': attempt,
    'size': size,
    'sha1': sha1,
    if (mediaPublication != null)
      'mediaPublication': mediaPublication!.toJson(),
  };

  /// Decodes an optional record, rejecting unsupported or inconsistent data.
  /// Invalid metadata invalidates the containing snapshot, rather than making
  /// an unverified body eligible for recovery or destructive partial cleanup.
  static OfflinePromotion? decode(
    Object? raw, {
    required int expectedSize,
    required String expectedSha1,
  }) {
    if (raw == null) return null;
    if (raw is! Map ||
        raw['version'] is! int ||
        !const [1, 2].contains(raw['version']) ||
        raw.length != (raw['version'] == 1 ? 4 : 5) ||
        raw['attempt'] is! String ||
        !_attemptPattern.hasMatch(raw['attempt'] as String) ||
        raw['size'] is! int ||
        (raw['size'] as int) <= 0 ||
        (raw['size'] as int) > maximumBytes ||
        (expectedSize > 0 && raw['size'] != expectedSize) ||
        raw['sha1'] is! String ||
        !_sha1Pattern.hasMatch(raw['sha1'] as String)) {
      throw const FormatException('Invalid offline promotion record');
    }
    final expected = expectedSha1.trim().toLowerCase();
    if (expected.isNotEmpty &&
        (!_sha1Pattern.hasMatch(expected) || raw['sha1'] != expected)) {
      throw const FormatException('Offline promotion checksum mismatch');
    }
    final publication = raw['version'] == 2
        ? OfflineMediaPublication.fromJson(raw['mediaPublication'])
        : null;
    if (publication != null &&
        (publication.copiedBytes > (raw['size'] as int) ||
            (publication.phase == OfflineMediaPublicationPhase.verified &&
                publication.copiedBytes != raw['size']))) {
      throw const FormatException('Invalid publication progress');
    }
    return OfflinePromotion(
      attempt: raw['attempt'] as String,
      size: raw['size'] as int,
      sha1: raw['sha1'] as String,
      mediaPublication: publication,
    );
  }
}
