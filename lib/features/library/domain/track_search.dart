import 'music_track.dart';

/// Filters an existing ordered collection without merging or reordering it.
abstract final class TrackSearch {
  static final _spaces = RegExp(r'\s+');

  static String normalize(String value) =>
      value.trim().toLowerCase().replaceAll(_spaces, ' ');

  static bool matches(MusicTrack track, String query) {
    final tokens = normalize(query)
        .split(' ')
        .where((token) => token.isNotEmpty);
    if (tokens.isEmpty) return true;
    return _matchesTokens(track, tokens);
  }

  static bool _matchesTokens(MusicTrack track, Iterable<String> tokens) {
    final text = normalize(
      '${track.displayTitle} ${track.artist} ${track.albumArtist} '
      '${track.album} ${track.fileName}',
    );
    return tokens.every(text.contains);
  }

  static List<MusicTrack> filter(Iterable<MusicTrack> tracks, String query) {
    final tokens = normalize(query)
        .split(' ')
        .where((token) => token.isNotEmpty)
        .toList();
    if (tokens.isEmpty) {
      return tracks is List<MusicTrack> ? tracks : tracks.toList();
    }
    return [
      for (final track in tracks)
        if (_matchesTokens(track, tokens)) track,
    ];
  }
}

/// Reuses an ordered projection while only playback/progress notifications change.
final class TrackSearchCache {
  List<MusicTrack>? _source;
  String _query = '';
  List<MusicTrack> _matches = const [];

  List<MusicTrack> filter(List<MusicTrack> tracks, String query) {
    final normalized = TrackSearch.normalize(query);
    if (identical(_source, tracks) && _query == normalized) return _matches;
    _source = tracks;
    _query = normalized;
    _matches = TrackSearch.filter(tracks, normalized);
    return _matches;
  }
}
