import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../../features/library/domain/music_track.dart';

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
