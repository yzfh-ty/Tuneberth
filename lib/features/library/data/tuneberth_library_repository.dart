import '../../../core/network/open115_gateway.dart';
import '../../../core/storage/music_database.dart';
import '../domain/library_merge.dart';
import '../domain/library_repository.dart';
import '../domain/music_playlist.dart';
import '../domain/music_track.dart';
import 'local_library_scanner.dart';

/// Concrete [LibraryRepository] backed by SQLite, 115 OpenAPI, and local folders.
class TuneberthLibraryRepository implements LibraryRepository {
  TuneberthLibraryRepository({
    required this._database,
    required this._cloudGateway,
    required this._localScanner,
  });

  final MusicDatabase _database;
  final Open115Gateway _cloudGateway;
  final LocalLibraryScanner _localScanner;

  @override
  Future<List<MusicTrack>> loadTracks() async {
    final all = await _database.getAllTracks();
    for (final track in all) {
      if (track.isCloud) {
        _cloudGateway.registerKnownTrack(track);
      }
    }
    return LibraryMerge.merge(all).tracks;
  }

  @override
  Future<List<MusicTrack>> search(String query) async {
    final all = await _database.getAllTracks();
    return LibraryMerge.merge(all, keyword: query).tracks;
  }

  Future<List<MusicTrack>> loadAllRawTracks() async {
    final all = await _database.getAllTracks();
    for (final track in all) {
      if (track.isCloud) {
        _cloudGateway.registerKnownTrack(track);
      }
    }
    return all;
  }

  Future<List<MusicTrack>> syncCloudDirectory(
    String directoryId, {
    void Function(int scannedFolders, int foundTracks)? onProgress,
    bool Function()? isCancelled,
  }) async {
    final existingCloud = await _database.getTracksBySource(
      MusicSourceType.cloud115,
    );
    final existingById = {for (final track in existingCloud) track.id: track};

    final fetched = await _cloudGateway.listTracksWithProgress(
      directoryId,
      onProgress: onProgress,
      isCancelled: isCancelled,
    );

    // Preserve previously cached metadata/lyrics/covers for unchanged cloud files.
    final merged = [
      for (final track in fetched)
        _preserveCachedCloudMetadata(track, existingById[track.id]),
    ];

    await _database.syncTracksForSource(MusicSourceType.cloud115, merged);
    for (final track in merged) {
      _cloudGateway.registerKnownTrack(track);
    }
    return merged;
  }

  Future<void> clearCloudTracks() {
    _cloudGateway.invalidateDownloadCache();
    return _database.deleteTracksBySource(MusicSourceType.cloud115);
  }

  Future<List<MusicTrack>> syncLocalFolders(
    List<String> folders, {
    void Function(int scannedFiles, int foundTracks)? onProgress,
    bool Function()? isCancelled,
  }) async {
    if (folders.isEmpty) {
      await _database.deleteTracksBySource(MusicSourceType.local);
      return const [];
    }

    final existingLocal = await _database.getTracksBySource(
      MusicSourceType.local,
    );
    final existingById = {for (final track in existingLocal) track.id: track};

    final scanned = await _localScanner.scanFolders(
      folders,
      existingById: existingById,
      onProgress: onProgress,
      isCancelled: isCancelled,
    );

    await _database.syncTracksForSource(MusicSourceType.local, scanned);
    return scanned;
  }

  Future<Set<String>> getFavoriteIds() => _database.getFavoriteIds();

  Future<void> setFavorite(String trackId, bool favorite) =>
      _database.setFavorite(trackId, favorite);

  Future<List<MusicPlaylist>> getPlaylists() => _database.getPlaylists();

  Future<int> createPlaylist(String name) => _database.createPlaylist(name);

  Future<void> renamePlaylist(int id, String name) =>
      _database.renamePlaylist(id, name);

  Future<void> deletePlaylist(int id) => _database.deletePlaylist(id);

  Future<void> addTrackToPlaylist(int playlistId, String trackId) =>
      _database.addTrackToPlaylist(playlistId, trackId);

  Future<void> removeTrackFromPlaylist(int playlistId, String trackId) =>
      _database.removeTrackFromPlaylist(playlistId, trackId);

  Future<void> recordPlayback(
    String trackId, {
    int positionMs = 0,
    bool incrementPlayCount = false,
  }) => _database.recordPlayback(
    trackId,
    positionMs: positionMs,
    incrementPlayCount: incrementPlayCount,
  );

  Future<int> getLastPositionMs(String trackId) =>
      _database.getLastPositionMs(trackId);

  Future<List<PlayHistoryEntry>> getRecentHistory({int limit = 50}) =>
      _database.getRecentHistory(limit: limit);

  static MusicTrack _preserveCachedCloudMetadata(
    MusicTrack fresh,
    MusicTrack? cached,
  ) {
    if (cached == null) return fresh;
    final sameFile =
        (fresh.sha1.isNotEmpty && fresh.sha1 == cached.sha1) ||
        (fresh.fileSize == cached.fileSize &&
            fresh.modifiedAt == cached.modifiedAt);
    if (!sameFile || !cached.metadataLoaded) return fresh;
    return fresh.copyWith(
      title: cached.title.isNotEmpty ? cached.title : fresh.title,
      artist: cached.artist.isNotEmpty ? cached.artist : fresh.artist,
      album: cached.album.isNotEmpty ? cached.album : fresh.album,
      albumArtist: cached.albumArtist,
      genre: cached.genre,
      year: cached.year,
      trackNumber: cached.trackNumber,
      discNumber: cached.discNumber,
      duration: cached.duration ?? fresh.duration,
      bitrate: cached.bitrate,
      sampleRate: cached.sampleRate,
      channels: cached.channels,
      lyrics: cached.lyrics,
      coverPath: cached.coverPath,
      metadataLoaded: true,
    );
  }
}
