import 'dart:convert';

/// Durable library identities only; never contains signed URLs or credentials.
final class PlaybackSessionSnapshot {
  PlaybackSessionSnapshot({
    required List<String> queueIds,
    required this.currentIndex,
    required this.position,
    List<String> nextUpIds = const [],
    this.shuffle,
  }) : queueIds = List.unmodifiable(queueIds),
       nextUpIds = List.unmodifiable(nextUpIds);

  final List<String> queueIds;
  final int currentIndex;
  final Duration position;
  final List<String> nextUpIds;
  final PlaybackShuffleSnapshot? shuffle;

  /// Replaces logical identities once, without dropping queue occurrences or
  /// losing the current position and shuffle traversal history.
  ///
  /// Every queued identity needs an explicit target; extra map entries are
  /// ignored. Several identities may share a target. Only next-up and shuffle
  /// remaining are deduplicated, retaining first occurrence order and omitting
  /// the current identity. This operation confers no media access permission.
  /// Invalid source sessions or incomplete/invalid targets fail without
  /// modifying this snapshot or the supplied mapping.
  PlaybackSessionSnapshot remapIdentities(Map<String, String> identities) {
    if (tryDecode(encode()) == null) {
      throw const FormatException('播放会话无效，无法迁移歌曲关联');
    }
    final targets = <String, String>{};
    for (final id in queueIds) {
      if (targets.containsKey(id)) continue;
      final target = identities[id];
      if (target == null || target.isEmpty || target.length > 512) {
        throw const FormatException('播放会话的歌曲关联不完整或无效');
      }
      targets[id] = target;
    }
    String remap(String id) => targets[id]!;
    final queue = queueIds.map(remap).toList();
    final current = queue[currentIndex];
    List<String> remapUnique(List<String> ids) {
      final seen = <String>{current};
      return [
        for (final id in ids)
          if (seen.add(remap(id))) remap(id),
      ];
    }

    final previousShuffle = shuffle;
    final result = PlaybackSessionSnapshot(
      queueIds: queue,
      currentIndex: currentIndex,
      position: position,
      nextUpIds: remapUnique(nextUpIds),
      shuffle: previousShuffle == null
          ? null
          : PlaybackShuffleSnapshot(
              historyIds: previousShuffle.historyIds.map(remap).toList(),
              cursor: previousShuffle.cursor,
              remainingIds: remapUnique(previousShuffle.remainingIds),
            ),
    );
    if (tryDecode(result.encode()) == null) {
      throw const FormatException('迁移后的播放会话超限或无效');
    }
    return result;
  }

  String encode() => jsonEncode({
    'version': 3,
    'queue': queueIds,
    'index': currentIndex,
    'positionMicroseconds': position.inMicroseconds,
    'nextUp': nextUpIds,
    'shuffle': shuffle?.toJson(),
  });

  static PlaybackSessionSnapshot? tryDecode(String? value) {
    if (value == null || value.isEmpty || value.length > 4000000) return null;
    try {
      final json = jsonDecode(value);
      if (json is! Map ||
          json['version'] is! int ||
          !const {1, 2, 3}.contains(json['version'])) {
        return null;
      }
      final microsecondPosition = json['version'] == 3;
      final ids = json['queue'];
      final index = json['index'];
      final position =
          json[microsecondPosition ? 'positionMicroseconds' : 'positionMs'];
      if (ids is! List ||
          ids.isEmpty ||
          ids.length > 10000 ||
          ids.any((id) => id is! String || id.isEmpty || id.length > 512) ||
          index is! int ||
          index < 0 ||
          index >= ids.length ||
          position is! int ||
          position < 0 ||
          position > (microsecondPosition ? 31536000000000 : 31536000000)) {
        return null;
      }
      final queueIds = ids.cast<String>();
      if (json['version'] == 1) {
        return PlaybackSessionSnapshot(
          queueIds: queueIds,
          currentIndex: index,
          position: Duration(milliseconds: position),
        );
      }
      final known = queueIds.toSet();
      final nextUp = _readIds(json['nextUp'], known, unique: true);
      if (nextUp == null) return null;
      PlaybackShuffleSnapshot? shuffle;
      final rawShuffle = json['shuffle'];
      if (rawShuffle != null) {
        if (rawShuffle is! Map) return null;
        final history = _readIds(rawShuffle['history'], known);
        final remaining = _readIds(
          rawShuffle['remaining'],
          known,
          unique: true,
        );
        final cursor = rawShuffle['cursor'];
        if (history == null ||
            history.isEmpty ||
            remaining == null ||
            cursor is! int ||
            cursor < 0 ||
            cursor >= history.length ||
            history[cursor] != queueIds[index] ||
            remaining.contains(queueIds[index])) {
          return null;
        }
        shuffle = PlaybackShuffleSnapshot(
          historyIds: history,
          cursor: cursor,
          remainingIds: remaining,
        );
      }
      return PlaybackSessionSnapshot(
        queueIds: ids.cast<String>(),
        currentIndex: index,
        position: microsecondPosition
            ? Duration(microseconds: position)
            : Duration(milliseconds: position),
        nextUpIds: nextUp,
        shuffle: shuffle,
      );
    } on FormatException {
      return null;
    }
  }

  static List<String>? _readIds(
    Object? value,
    Set<String> known, {
    bool unique = false,
  }) {
    if (value is! List || value.length > PlaybackShuffleSnapshot.maxHistory) {
      return null;
    }
    final result = <String>[];
    final seen = <String>{};
    for (final id in value) {
      if (id is! String || !known.contains(id) || (unique && !seen.add(id))) {
        return null;
      }
      result.add(id);
    }
    return result;
  }
}

/// Logical shuffle history only. Runtime occurrences, native candidates and
/// random generators are deliberately absent from the durable session.
final class PlaybackShuffleSnapshot {
  PlaybackShuffleSnapshot({
    required List<String> historyIds,
    required this.cursor,
    required List<String> remainingIds,
  }) : historyIds = List.unmodifiable(historyIds),
       remainingIds = List.unmodifiable(remainingIds);

  static const maxHistory = 10000;
  final List<String> historyIds;
  final int cursor;
  final List<String> remainingIds;

  Map<String, Object> toJson() => {
    'history': historyIds,
    'cursor': cursor,
    'remaining': remainingIds,
  };
}
