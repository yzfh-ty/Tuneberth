import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../../features/library/domain/music_track.dart';

/// A durable logical reference even when no music row was present in a backup.
/// Unknown source metadata remains unknown; neither variant grants media access.
final class RestoredTrackReference {
  const RestoredTrackReference({
    required this.libraryId,
    required this.trackId,
    this.knownOrigin,
  });

  final String libraryId;
  final String trackId;
  final RestoredTrackOrigin? knownOrigin;

  String get mappedId => backupRestoredTrackId(libraryId, trackId);

  void validate() {
    if (libraryId.length != 32 ||
        !RegExp(r'^[0-9a-f]{32}$').hasMatch(libraryId) ||
        trackId.isEmpty ||
        trackId.length > 512 ||
        utf8.decode(utf8.encode(trackId)) != trackId) {
      throw const FormatException('恢复歌曲引用无效');
    }
    final origin = knownOrigin;
    if (origin != null) {
      origin.validate();
      if (origin.libraryId != libraryId || origin.trackId != trackId) {
        throw const FormatException('恢复歌曲引用的来源不一致');
      }
    }
  }

  /// Combines knowledge, never authorization. A local identity may have become
  /// pinned between two otherwise identical source-library snapshots.
  RestoredTrackReference mergedWith(RestoredTrackReference other) {
    validate();
    other.validate();
    if (libraryId != other.libraryId || trackId != other.trackId) {
      throw const FormatException('恢复歌曲引用冲突');
    }
    final first = knownOrigin;
    final second = other.knownOrigin;
    if (first != null &&
        second != null &&
        first.sourceType != second.sourceType) {
      throw const FormatException('恢复歌曲引用的来源类型冲突');
    }
    final known = first ?? second;
    return RestoredTrackReference(
      libraryId: libraryId,
      trackId: trackId,
      knownOrigin: known == null
          ? null
          : RestoredTrackOrigin(
              libraryId: libraryId,
              trackId: trackId,
              sourceType: known.sourceType,
              wasLocalIdentityPinned:
                  (first?.wasLocalIdentityPinned ?? false) ||
                  (second?.wasLocalIdentityPinned ?? false),
            ),
    );
  }

  Map<String, Object?> toJson() {
    validate();
    return {
      'libraryId': libraryId,
      'trackId': trackId,
      'knownOrigin': knownOrigin?.toJson(),
    };
  }

  static RestoredTrackReference fromJson(Object? value) {
    if (value is! Map ||
        value.length != 3 ||
        !value.keys.toSet().containsAll({
          'libraryId',
          'trackId',
          'knownOrigin',
        }) ||
        value['libraryId'] is! String ||
        value['trackId'] is! String) {
      throw const FormatException('恢复歌曲引用无效');
    }
    final reference = RestoredTrackReference(
      libraryId: value['libraryId'] as String,
      trackId: value['trackId'] as String,
      knownOrigin: value['knownOrigin'] == null
          ? null
          : RestoredTrackOrigin.fromJson(value['knownOrigin']),
    );
    reference.validate();
    return reference;
  }

  @override
  bool operator ==(Object other) =>
      other is RestoredTrackReference &&
      libraryId == other.libraryId &&
      trackId == other.trackId &&
      knownOrigin == other.knownOrigin;

  @override
  int get hashCode => Object.hash(libraryId, trackId, knownOrigin);
}

/// Imported IDs live in an explicit namespace; neither an old path nor a
/// cloud file ID can claim an existing playable row in the destination.
String backupRestoredTrackId(String libraryId, String originalTrackId) =>
    'restore:$libraryId:${sha256.convert(utf8.encode(originalTrackId))}';

RestoredTrackOrigin backupTrackOrigin(String libraryId, MusicTrack track) =>
    track.restoredFrom ??
    RestoredTrackOrigin(
      libraryId: libraryId,
      trackId: track.id,
      sourceType: track.sourceType,
      wasLocalIdentityPinned: track.localIdentityPinned,
    );

String backupMappedTrackId(String libraryId, MusicTrack track) {
  final origin = backupTrackOrigin(libraryId, track);
  return backupRestoredTrackId(origin.libraryId, origin.trackId);
}
