import 'music_track.dart';

/// A complete, immutable preview. Preparing it never changes the catalog or
/// moves files; only the repository that produced it can commit it.
final class LocalFolderRelocationPlan {
  LocalFolderRelocationPlan({
    required this.oldRoot,
    required this.newRoot,
    required this.expectedRevision,
    required Iterable<String> roots,
    required Iterable<MusicTrack> tracks,
    required Iterable<String> affectedTrackIds,
  }) : roots = List.unmodifiable(roots),
       tracks = List.unmodifiable(tracks),
       affectedTrackIds = Set.unmodifiable(affectedTrackIds);

  final String oldRoot;
  final String newRoot;
  final int expectedRevision;
  final List<String> roots;

  /// The complete next local snapshot, including unrelated local imports.
  final List<MusicTrack> tracks;
  final Set<String> affectedTrackIds;
  int get trackCount => affectedTrackIds.length;
}

/// Actual durable outcome. Cancellation after the transaction starts cannot
/// turn a committed relocation into an apparent no-op.
final class LocalFolderRelocationResult {
  LocalFolderRelocationResult({
    required Iterable<String> roots,
    required Iterable<MusicTrack> tracks,
    required Iterable<String> affectedTrackIds,
  }) : roots = List.unmodifiable(roots),
       tracks = List.unmodifiable(tracks),
       affectedTrackIds = Set.unmodifiable(affectedTrackIds);

  final List<String> roots;
  final List<MusicTrack> tracks;
  final Set<String> affectedTrackIds;
}

/// One SQLite-consistent source snapshot. Null roots mean legacy preferences
/// have not been imported yet; an initialized empty list is authoritative.
final class LocalLibrarySnapshot {
  LocalLibrarySnapshot({
    required this.revision,
    required Iterable<String>? roots,
    required Iterable<MusicTrack> tracks,
    required Iterable<String> reservedIdentityIds,
  }) : roots = roots == null ? null : List.unmodifiable(roots),
       tracks = List.unmodifiable(tracks),
       reservedIdentityIds = Set.unmodifiable(reservedIdentityIds);

  final int revision;
  final List<String>? roots;
  final List<MusicTrack> tracks;

  /// Includes tombstones. A deleted opaque identity must never be handed to a
  /// different file whose historical path hash happens to be that identity.
  final Set<String> reservedIdentityIds;
}

final class LocalFolderRelocationException implements Exception {
  const LocalFolderRelocationException(
    this.message, {
    this.isCancelled = false,
    this.isStale = false,
  });

  final String message;
  final bool isCancelled;
  final bool isStale;

  @override
  String toString() => message;
}
