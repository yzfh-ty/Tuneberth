import '../../features/library/domain/music_track.dart';
import '../../features/library/domain/track_metadata_override.dart';
import '../backup/backup_restore_identity.dart';

/// One transaction-consistent, immutable copy of user data stored in SQLite.
///
/// This is a data snapshot, not a restore authorization or a portable media
/// grant. In particular, existing cloud rows have no persisted account scope;
/// neither their IDs nor the account signed in at export time proves ownership.
/// File paths, content URIs and pinned IDs also retain their existing meaning
/// and must not be rebound to other files merely by importing this snapshot.
/// Invalid or unknown stored values fail export; the backup reader does not
/// apply playback's tolerant defaults or silently normalize stored metadata.
final class MusicDatabaseBackupSnapshot {
  MusicDatabaseBackupSnapshot({
    required this.catalogRevision,
    required this.localRevision,
    required Iterable<BackupTrackRecord> tracks,
    required Iterable<BackupFavoriteRecord> favorites,
    required Iterable<BackupPlaylistRecord> playlists,
    required Iterable<BackupPlaylistItemRecord> playlistItems,
    required Iterable<BackupHistoryRecord> history,
    required Iterable<String>? localRoots,
    required Iterable<String> reservedIdentityIds,
    Iterable<RestoredTrackOrigin> restoredIdentityReservations = const [],
    Iterable<BackupPlaylistOriginTombstone> restoredPlaylistTombstones =
        const [],
    Map<String, RestoredTrackReference> trackReferences = const {},
    Iterable<BackupMetadataOverrideRecord> metadataOverrides = const [],
  }) : tracks = List.unmodifiable(tracks),
       metadataOverrides = List.unmodifiable(metadataOverrides),
       favorites = List.unmodifiable(favorites),
       playlists = List.unmodifiable(playlists),
       playlistItems = List.unmodifiable(playlistItems),
       history = List.unmodifiable(history),
       localRoots = localRoots == null ? null : List.unmodifiable(localRoots),
       reservedIdentityIds = Set.unmodifiable(reservedIdentityIds),
       restoredIdentityReservations = List.unmodifiable(
         restoredIdentityReservations,
       ),
       restoredPlaylistTombstones = List.unmodifiable(
         restoredPlaylistTombstones,
       ),
       trackReferences = Map.unmodifiable(trackReferences);

  final int catalogRevision;
  final int localRevision;
  final List<BackupTrackRecord> tracks;
  final List<BackupMetadataOverrideRecord> metadataOverrides;
  final List<BackupFavoriteRecord> favorites;
  final List<BackupPlaylistRecord> playlists;

  /// Original stored positions are retained, including gaps and ties. Export
  /// must not silently normalize them to a UI list's consecutive indexes.
  final List<BackupPlaylistItemRecord> playlistItems;

  /// Every stored history row, independent of recent-history UI page limits.
  final List<BackupHistoryRecord> history;

  /// Null means legacy sources have not been initialized. An empty initialized
  /// list is authoritative and must not fall back to old preference roots.
  final List<String>? localRoots;

  /// Includes tombstones whose music row was deleted. Reservations prevent
  /// later scans from assigning another file an old opaque business identity.
  final Set<String> reservedIdentityIds;

  /// Imported tombstones retain their original library provenance without
  /// reserving another library's raw ID in this device's local scanner.
  final List<RestoredTrackOrigin> restoredIdentityReservations;
  final List<BackupPlaylistOriginTombstone> restoredPlaylistTombstones;

  /// Keys are identities used inside this snapshot's settings. Database
  /// captures use canonical mapped IDs; imported archives may use raw IDs.
  final Map<String, RestoredTrackReference> trackReferences;
}

final class BackupMetadataOverrideRecord {
  const BackupMetadataOverrideRecord({
    required this.trackId,
    required this.value,
    required this.updatedAtMillis,
  });

  final String trackId;
  final TrackMetadataOverride value;
  final int updatedAtMillis;
}

final class BackupPlaylistOriginTombstone {
  const BackupPlaylistOriginTombstone({
    required this.libraryId,
    required this.playlistId,
  });

  final String libraryId;
  final int playlistId;
}

final class BackupTrackRecord {
  const BackupTrackRecord({required this.track, required this.updatedAtMillis});

  /// MusicTrack and all of its values are immutable. No account provenance is
  /// added here; cloud ownership remains unknown in the current DB schema.
  final MusicTrack track;
  final int updatedAtMillis;
}

final class BackupFavoriteRecord {
  const BackupFavoriteRecord({
    required this.trackId,
    required this.createdAtMillis,
  });

  final String trackId;
  final int createdAtMillis;
}

final class BackupPlaylistRecord {
  const BackupPlaylistRecord({
    required this.id,
    required this.name,
    required this.createdAtMillis,
    required this.updatedAtMillis,
    this.originLibraryId,
    this.originPlaylistId,
  });

  final int id;
  final String name;
  final int createdAtMillis;
  final int updatedAtMillis;
  final String? originLibraryId;
  final int? originPlaylistId;
}

final class BackupPlaylistItemRecord {
  const BackupPlaylistItemRecord({
    required this.playlistId,
    required this.trackId,
    required this.position,
  });

  final int playlistId;
  final String trackId;
  final int position;
}

final class BackupHistoryRecord {
  const BackupHistoryRecord({
    required this.trackId,
    required this.lastPositionMs,
    required this.playCount,
    required this.lastPlayedAtMillis,
  });

  final String trackId;
  final int lastPositionMs;
  final int playCount;
  final int lastPlayedAtMillis;
}
