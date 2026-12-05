import '../../features/library/domain/music_track.dart';
import '../../features/playback/domain/playback_source.dart';
import 'open115_models.dart';
import 'open_api_gateway.dart';

/// Player-facing cloud operations served by the authentication owner.
///
/// These operations expose results, cancellation and progress without giving
/// consumers a credentials store, an HTTP client or a token-refresh method.
/// Synchronous registration/invalidation must be observed by the next command
/// on the same connection. Closing that connection must not close its owner.
abstract interface class Cloud115Gateway implements OpenApiGateway {
  int get sessionEpoch;
  void registerKnownTrack(MusicTrack track);
  void invalidateDownloadCache([String? trackId]);

  Future<List<MusicTrack>> listTracksWithProgress(
    String directoryId, {
    void Function(int scannedFolders, int foundTracks)? onProgress,
    bool Function()? isCancelled,
  });
  Future<List<CloudFolder>> listFolders(String parentId);
  Future<MusicTrack> enrichTrack(
    MusicTrack track, {
    bool Function()? isCancelled,
  });
  Future<List<MusicTrack>> enrichTracks(
    List<MusicTrack> tracks, {
    bool Function()? isCancelled,
    void Function(int completed, int total)? onProgress,
  });

  @override
  Future<PlaybackSource> resolvePlayback(
    String trackId, {
    String? pickCode,
    bool forceRefresh = false,
  });
}
