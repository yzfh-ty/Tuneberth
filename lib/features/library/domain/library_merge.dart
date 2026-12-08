import 'music_track.dart';
import 'track_search.dart';
import 'track_metadata_override.dart';

enum LibrarySourceFilter { all, cloud115, local, unresolved }

enum LibrarySortOrder { title, artist, album, recent }

final class LibraryMergeStats {
  const LibraryMergeStats({
    required this.sourceCount,
    required this.visibleCount,
    required this.duplicateCount,
    required this.localPreferredCount,
    required this.qualityPreferredCount,
  });

  final int sourceCount;
  final int visibleCount;
  final int duplicateCount;
  final int localPreferredCount;
  final int qualityPreferredCount;
}

final class LibraryMergeResult {
  const LibraryMergeResult({required this.tracks, required this.stats});

  final List<MusicTrack> tracks;
  final LibraryMergeStats stats;
}

/// De-duplicates cloud and local music tracks while preferring local files on
/// exact content matches and higher audio quality on fuzzy track matches.
abstract final class LibraryMerge {
  static final _trackPrefixPattern = RegExp(r'^\s*\d{1,3}(?:\s*[-_.]\s*|\s+)');
  static final _whitespacePattern = RegExp(r'\s+');
  static const _unknownArtistLabels = {
    '',
    'unknown',
    'unknown artist',
    '<unknown>',
    '未知',
    '未知艺术家',
    '未知歌手',
  };
  static const _unknownAlbumLabels = {
    '',
    'unknown',
    'unknown album',
    '<unknown>',
    '未知',
    '未知专辑',
  };

  static LibraryMergeResult merge(
    List<MusicTrack> sourceTracks, {
    String keyword = '',
    LibrarySourceFilter sourceFilter = LibrarySourceFilter.all,
    LibrarySortOrder sortOrder = LibrarySortOrder.title,
    Map<String, TrackMetadataOverride> metadataOverrides = const {},
  }) {
    final filteredSources = switch (sourceFilter) {
      LibrarySourceFilter.all => sourceTracks,
      LibrarySourceFilter.cloud115 =>
        sourceTracks.where((t) => t.isCloud).toList(),
      LibrarySourceFilter.local =>
        sourceTracks.where((t) => t.isLocal).toList(),
      LibrarySourceFilter.unresolved =>
        sourceTracks.where((t) => t.needsRelink).toList(),
    };

    // 1. Exact SHA-1 deduplication (prefers local copy, then higher quality).
    final exactGroups = <String, List<MusicTrack>>{};
    final remaining = <MusicTrack>[];
    for (final track in filteredSources) {
      final digest = track.sha1.trim().toLowerCase();
      if (!track.needsRelink && digest.isNotEmpty) {
        exactGroups.putIfAbsent(digest, () => []).add(track);
      } else {
        remaining.add(track);
      }
    }

    final exactWinners = <MusicTrack>[];
    var localPreferred = 0;
    for (final group in exactGroups.values) {
      final winner = _pickBest(group, _compareExactPreference);
      exactWinners.add(winner);
      if (group.length > 1 && winner.isLocal) {
        localPreferred += group.length - 1;
      }
    }

    // 2. Fuzzy matches need known title, artist, and duration. Every member must
    // agree on duration and any known album so incomplete metadata cannot join
    // different recordings or bridge otherwise incompatible groups.
    final candidates = [...exactWinners, ...remaining];
    final songGroups = <String, List<List<MusicTrack>>>{};
    final ungrouped = <MusicTrack>[];

    for (final track in candidates) {
      final key = _songKey(track);
      if (key.isEmpty) {
        ungrouped.add(track);
        continue;
      }
      final buckets = songGroups.putIfAbsent(key, () => []);
      List<MusicTrack>? matchingBucket;
      for (final bucket in buckets) {
        if (bucket.every((other) => _fuzzyCompatible(track, other))) {
          matchingBucket = bucket;
          break;
        }
      }
      if (matchingBucket == null) {
        buckets.add([track]);
      } else {
        matchingBucket.add(track);
      }
    }

    final deduped = <MusicTrack>[...ungrouped];
    var qualityPreferred = 0;
    for (final buckets in songGroups.values) {
      for (final group in buckets) {
        final winner = _pickBest(group, _compareQualityPreference);
        deduped.add(winner);
        if (group.length > 1) {
          qualityPreferred += group.length - 1;
        }
      }
    }

    final totalDuplicates = (filteredSources.length - deduped.length).clamp(
      0,
      filteredSources.length,
    );

    // Source tags retain their identity role in conservative fuzzy matching.
    // User labels affect display/search/grouping only after selecting winners.
    final effective = [
      for (final track in deduped)
        metadataOverrides[track.id]?.apply(track) ?? track,
    ];
    final visible = keyword.trim().isEmpty
        ? effective
        : TrackSearch.filter(effective, keyword);

    visible.sort((a, b) => _compareSort(a, b, sortOrder));

    return LibraryMergeResult(
      tracks: visible,
      stats: LibraryMergeStats(
        sourceCount: filteredSources.length,
        visibleCount: visible.length,
        duplicateCount: totalDuplicates,
        localPreferredCount: localPreferred,
        qualityPreferredCount: qualityPreferred,
      ),
    );
  }

  static MusicTrack _pickBest(
    List<MusicTrack> group,
    int Function(MusicTrack a, MusicTrack b) compare,
  ) {
    var best = group.first;
    for (var i = 1; i < group.length; i++) {
      if (compare(group[i], best) > 0) {
        best = group[i];
      }
    }
    return best;
  }

  static int _compareExactPreference(MusicTrack a, MusicTrack b) {
    final localCmp = (a.isLocal ? 1 : 0).compareTo(b.isLocal ? 1 : 0);
    if (localCmp != 0) return localCmp;
    return _compareQualityScore(a, b);
  }

  static int _compareQualityPreference(MusicTrack a, MusicTrack b) {
    final qualityCmp = _compareQualityScore(a, b);
    if (qualityCmp != 0) return qualityCmp;
    return (a.isLocal ? 1 : 0).compareTo(b.isLocal ? 1 : 0);
  }

  static int _compareQualityScore(MusicTrack a, MusicTrack b) {
    var cmp = (a.isLossless ? 1 : 0).compareTo(b.isLossless ? 1 : 0);
    if (cmp != 0) return cmp;
    cmp = a.sampleRate.compareTo(b.sampleRate);
    if (cmp != 0) return cmp;
    cmp = a.bitrate.compareTo(b.bitrate);
    if (cmp != 0) return cmp;
    cmp = a.fileSize.compareTo(b.fileSize);
    if (cmp != 0) return cmp;
    return (a.metadataLoaded ? 1 : 0).compareTo(b.metadataLoaded ? 1 : 0);
  }

  static int _compareSort(
    MusicTrack a,
    MusicTrack b,
    LibrarySortOrder sortOrder,
  ) {
    return switch (sortOrder) {
      LibrarySortOrder.title => _compareStrings(
        a.displayTitle,
        b.displayTitle,
        fallbackA: a.artist,
        fallbackB: b.artist,
      ),
      LibrarySortOrder.artist => _compareStrings(
        a.displayArtist,
        b.displayArtist,
        fallbackA: a.displayTitle,
        fallbackB: b.displayTitle,
      ),
      LibrarySortOrder.album => _compareStrings(
        a.displayAlbum,
        b.displayAlbum,
        fallbackA: a.displayTitle,
        fallbackB: b.displayTitle,
      ),
      LibrarySortOrder.recent => b.modifiedAt.compareTo(a.modifiedAt),
    };
  }

  static int _compareStrings(
    String a,
    String b, {
    required String fallbackA,
    required String fallbackB,
  }) {
    final cmp = _normalize(a).compareTo(_normalize(b));
    if (cmp != 0) return cmp;
    return _normalize(fallbackA).compareTo(_normalize(fallbackB));
  }

  static String _songKey(MusicTrack track) {
    if (track.needsRelink) return '';
    final title = track.displayTitle.replaceFirst(_trackPrefixPattern, '');
    final normalizedTitle = _normalize(title);
    if (normalizedTitle.isEmpty) return '';
    final normalizedArtist = _normalize(track.artist);
    if (_unknownArtistLabels.contains(normalizedArtist) ||
        (track.duration?.inMilliseconds ?? 0) <= 0) {
      return '';
    }
    return '$normalizedTitle|$normalizedArtist';
  }

  static bool _fuzzyCompatible(MusicTrack a, MusicTrack b) {
    final aMs = a.duration?.inMilliseconds ?? 0;
    final bMs = b.duration?.inMilliseconds ?? 0;
    if (aMs <= 0 || bMs <= 0 || (aMs - bMs).abs() > 3000) {
      return false;
    }
    final aAlbum = _normalize(a.album);
    final bAlbum = _normalize(b.album);
    return _unknownAlbumLabels.contains(aAlbum) ||
        _unknownAlbumLabels.contains(bAlbum) ||
        aAlbum == bAlbum;
  }

  static String _normalize(String text) {
    return text.trim().toLowerCase().replaceAll(_whitespacePattern, ' ');
  }
}
