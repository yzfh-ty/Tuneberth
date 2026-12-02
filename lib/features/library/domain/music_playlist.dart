final class MusicPlaylist {
  const MusicPlaylist({
    required this.id,
    required this.name,
    required this.trackIds,
    required this.createdAt,
    required this.updatedAt,
  });

  final int id;
  final String name;
  final List<String> trackIds;
  final DateTime createdAt;
  final DateTime updatedAt;

  int get trackCount => trackIds.length;
}

final class PlayHistoryEntry {
  const PlayHistoryEntry({
    required this.trackId,
    required this.lastPositionMs,
    required this.playCount,
    required this.lastPlayedAt,
  });

  final String trackId;
  final int lastPositionMs;
  final int playCount;
  final DateTime lastPlayedAt;
}
