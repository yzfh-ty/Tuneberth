import 'music_playlist.dart';
import 'music_track.dart';

/// One committed database view, shared by the UI and the download owner.
/// Revision is durable across connections and process restarts; it is separate
/// from a transport's boot identity and its progress/snapshot revision.
final class LibraryCatalogSnapshot {
  LibraryCatalogSnapshot({
    required this.revision,
    required Iterable<MusicTrack> tracks,
    required Iterable<String> favoriteIds,
    required Iterable<MusicPlaylist> playlists,
  }) : tracks = List.unmodifiable(tracks),
       favoriteIds = Set.unmodifiable(favoriteIds),
       playlists = List.unmodifiable([
         for (final playlist in playlists)
           MusicPlaylist(
             id: playlist.id,
             name: playlist.name,
             trackIds: List.unmodifiable(playlist.trackIds),
             createdAt: playlist.createdAt,
             updatedAt: playlist.updatedAt,
           ),
       ]);

  final int revision;
  final List<MusicTrack> tracks;
  final Set<String> favoriteIds;
  final List<MusicPlaylist> playlists;
}

final class LibraryCatalogUnavailableException implements Exception {
  const LibraryCatalogUnavailableException();

  @override
  String toString() => '曲库变更尚未确认，请刷新后重试';
}
