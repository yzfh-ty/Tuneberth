import '../../library/domain/track_search.dart';
import 'offline_download.dart';

enum OfflineEntryFilter {
  all('全部'),
  completed('已完成'),
  active('进行中'),
  paused('已暂停'),
  failed('失败'),
  cancelled('已取消');

  const OfflineEntryFilter(this.label);
  final String label;

  bool matches(OfflineDownload entry) => switch (this) {
    all => true,
    completed => entry.isComplete,
    active => entry.isActive,
    paused => entry.isPaused,
    failed => entry.status == OfflineDownloadStatus.failed,
    cancelled => entry.status == OfflineDownloadStatus.cancelled,
  };
}

enum OfflineEntrySort {
  original('原顺序'),
  title('歌名'),
  artist('艺术家'),
  size('大小');

  const OfflineEntrySort(this.label);
  final String label;
}

/// Projects immutable manager snapshots without copying song metadata. A fresh
/// progress snapshot updates entry references, but reuses the filtered order
/// unless membership, source order or a currently relevant search/sort key
/// changes. Playback/favorite notifications can reuse the same snapshot/result.
final class OfflineDownloadProjection {
  List<OfflineDownload>? _source;
  String _query = '';
  OfflineEntryFilter _filter = OfflineEntryFilter.all;
  OfflineEntrySort _sort = OfflineEntrySort.original;
  List<int> _indices = const [];
  List<OfflineDownload> _result = const [];

  List<OfflineDownload> project(
    List<OfflineDownload> source, {
    String query = '',
    OfflineEntryFilter filter = OfflineEntryFilter.all,
    OfflineEntrySort sort = OfflineEntrySort.original,
  }) {
    final normalized = TrackSearch.normalize(query);
    final sameOptions =
        normalized == _query && filter == _filter && sort == _sort;
    final previous = _source;
    if (sameOptions && identical(source, previous)) return _result;
    var sameOrder =
        sameOptions && previous != null && previous.length == source.length;
    var sameEntries = sameOrder;
    if (sameOrder) {
      for (var i = 0; i < source.length; i++) {
        if (!identical(source[i], previous[i])) sameEntries = false;
        if (!_sameKeys(previous[i], source[i], normalized, filter, sort)) {
          sameOrder = false;
          break;
        }
      }
    }
    if (!sameOrder) {
      final indices = [
        for (var i = 0; i < source.length; i++)
          if (filter.matches(source[i]) &&
              TrackSearch.matches(source[i].track, normalized))
            i,
      ];
      if (sort != OfflineEntrySort.original) {
        indices.sort((a, b) {
          final left = source[a];
          final right = source[b];
          final comparison = switch (sort) {
            OfflineEntrySort.original => 0,
            OfflineEntrySort.title =>
              left.track.displayTitle.toLowerCase().compareTo(
                right.track.displayTitle.toLowerCase(),
              ),
            OfflineEntrySort.artist =>
              left.track.displayArtist.toLowerCase().compareTo(
                right.track.displayArtist.toLowerCase(),
              ),
            OfflineEntrySort.size => sizeOf(left).compareTo(sizeOf(right)),
          };
          return comparison == 0 ? a.compareTo(b) : comparison;
        });
      }
      _indices = indices;
    }
    _source = source;
    _query = normalized;
    _filter = filter;
    _sort = sort;
    if (!sameOrder || !sameEntries) {
      _result = List.unmodifiable([for (final i in _indices) source[i]]);
    }
    return _result;
  }

  static int sizeOf(OfflineDownload entry) => entry.isComplete
      ? entry.receivedBytes
      : entry.totalBytes > 0
      ? entry.totalBytes
      : entry.track.fileSize > 0
      ? entry.track.fileSize
      : entry.receivedBytes;

  static bool _sameKeys(
    OfflineDownload a,
    OfflineDownload b,
    String query,
    OfflineEntryFilter filter,
    OfflineEntrySort sort,
  ) {
    if (a.id != b.id || filter.matches(a) != filter.matches(b)) return false;
    final left = a.track;
    final right = b.track;
    if (query.isNotEmpty &&
        (left.title != right.title ||
            left.artist != right.artist ||
            left.albumArtist != right.albumArtist ||
            left.album != right.album ||
            left.fileName != right.fileName)) {
      return false;
    }
    return switch (sort) {
      OfflineEntrySort.original => true,
      OfflineEntrySort.title => left.displayTitle == right.displayTitle,
      OfflineEntrySort.artist => left.displayArtist == right.displayArtist,
      OfflineEntrySort.size => sizeOf(a) == sizeOf(b),
    };
  }
}
