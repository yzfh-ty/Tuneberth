import 'package:flutter/material.dart';

import '../../../app/app_theme.dart';
import '../../../shared/widgets/empty_state.dart';
import '../../../shared/widgets/track_artwork.dart';
import '../../../shared/widgets/track_list_tile.dart';
import '../domain/library_collections.dart';
import '../domain/music_track.dart';

enum LibraryBrowseMode { songs, albums, artists }

/// Collection navigation stays inside the existing library destination.
class LibraryCollectionsView extends StatefulWidget {
  const LibraryCollectionsView({
    super.key,
    required this.collections,
    required this.mode,
    required this.query,
    required this.horizontalPadding,
    required this.trackBuilder,
    required this.onPlay,
    required this.onQueueAll,
    required this.onClearFilters,
  });

  final LibraryCollections collections;
  final LibraryBrowseMode mode;
  final String query;
  final double horizontalPadding;
  final Widget Function(MusicTrack, List<MusicTrack>, int) trackBuilder;
  final ValueChanged<List<MusicTrack>> onPlay;
  final ValueChanged<List<MusicTrack>> onQueueAll;
  final VoidCallback onClearFilters;

  @override
  State<LibraryCollectionsView> createState() => _LibraryCollectionsViewState();
}

class _LibraryCollectionsViewState extends State<LibraryCollectionsView> {
  String? _albumId;
  String? _artistId;

  @override
  void didUpdateWidget(covariant LibraryCollectionsView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.mode != widget.mode) {
      _albumId = null;
      _artistId = null;
    }
    if (_albumId != null && widget.collections.albumById(_albumId!) == null) {
      _albumId = null;
    }
    if (_artistId != null &&
        widget.collections.artistById(_artistId!) == null) {
      _artistId = null;
    }
  }

  @override
  Widget build(BuildContext context) {
    final album = _albumId == null
        ? null
        : widget.collections.albumById(_albumId!);
    final artist = _artistId == null
        ? null
        : widget.collections.artistById(_artistId!);
    if (album != null) return _albumDetail(album, artist);
    if (artist != null) return _artistDetail(artist);
    final query = _normalize(widget.query);
    if (widget.mode == LibraryBrowseMode.albums) {
      final albums = widget.collections.albums
          .where((album) => _matchesAlbum(album, query))
          .toList();
      if (albums.isEmpty) return _empty('专辑');
      return _albumGrid(albums);
    }
    final artists = widget.collections.artists
        .where((artist) => _matchesArtist(artist, query))
        .toList();
    if (artists.isEmpty) return _empty('艺术家');
    return _grid(artists.length, (context, index) {
      final artist = artists[index];
      return _CollectionTile(
        key: ValueKey('artist-${artist.id}'),
        track: artist.artworkTrack,
        title: artist.name,
        subtitle: '${artist.albumCount} 张专辑 · ${artist.trackCount} 首',
        detail: _duration(artist.totalDuration, artist.hasUnknownDuration),
        artist: true,
        onTap: () => setState(() => _artistId = artist.id),
      );
    }, key: const ValueKey('library-artists-grid'));
  }

  Widget _empty(String label) => EmptyState(
    icon: Icons.search_off_outlined,
    title: '没有匹配的$label',
    message: '尝试更换关键词或切换来源筛选。',
    actionLabel: '清空筛选',
    onAction: widget.onClearFilters,
  );

  Widget _albumGrid(List<AlbumCollection> albums) =>
      _grid(albums.length, (context, index) {
        final album = albums[index];
        return _CollectionTile(
          key: ValueKey('album-${album.id}'),
          track: album.artworkTrack,
          title: _albumTitle(album),
          subtitle: album.artistName,
          detail:
              '${album.trackCount} 首 · '
              '${_duration(album.totalDuration, album.hasUnknownDuration)}',
          onTap: () => setState(() => _albumId = album.id),
        );
      }, key: const ValueKey('library-albums-grid'));

  Widget _grid(int count, IndexedWidgetBuilder builder, {Key? key}) =>
      GridView.builder(
        key: key,
        padding: EdgeInsets.fromLTRB(
          widget.horizontalPadding - 8,
          0,
          widget.horizontalPadding - 8,
          24,
        ),
        gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
          maxCrossAxisExtent: 420,
          mainAxisExtent: 108,
          crossAxisSpacing: 12,
          mainAxisSpacing: 4,
        ),
        itemCount: count,
        itemBuilder: builder,
      );

  Widget _albumDetail(AlbumCollection album, ArtistCollection? artist) {
    final tracks = album.tracks;
    final discs = tracks.map((track) => _disc(track)).toSet();
    return Column(
      key: ValueKey('album-detail-${album.id}'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _detailHeader(
          onBack: () => setState(() => _albumId = null),
          backLabel: artist == null ? '返回专辑' : '返回艺术家',
          track: album.artworkTrack,
          title: _albumTitle(album),
          subtitle: album.artistName,
          detail:
              '${album.trackCount} 首 · '
              '${_duration(album.totalDuration, album.hasUnknownDuration)}',
          playLabel: '播放专辑',
          tracks: tracks,
        ),
        Expanded(
          child: ListView.builder(
            key: const ValueKey('album-detail-tracks'),
            padding: EdgeInsets.fromLTRB(
              widget.horizontalPadding - 8,
              0,
              widget.horizontalPadding - 8,
              24,
            ),
            itemCount: tracks.length,
            itemBuilder: (context, index) {
              final track = tracks[index];
              return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (discs.length > 1 &&
                      (index == 0 || _disc(tracks[index - 1]) != _disc(track)))
                    Padding(
                      padding: const EdgeInsets.fromLTRB(12, 12, 12, 4),
                      child: Text(
                        '碟 ${_disc(track)}',
                        style: Theme.of(context).textTheme.labelLarge,
                      ),
                    ),
                  widget.trackBuilder(track, tracks, index),
                ],
              );
            },
          ),
        ),
      ],
    );
  }

  Widget _artistDetail(ArtistCollection artist) => Column(
    key: ValueKey('artist-detail-${artist.id}'),
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      _detailHeader(
        onBack: () => setState(() => _artistId = null),
        backLabel: '返回艺术家',
        track: artist.artworkTrack,
        title: artist.name,
        subtitle: '${artist.albumCount} 张专辑 · ${artist.trackCount} 首歌曲',
        detail: _duration(artist.totalDuration, artist.hasUnknownDuration),
        playLabel: '播放艺术家',
        tracks: artist.tracks,
        artist: true,
      ),
      Padding(
        padding: EdgeInsets.fromLTRB(widget.horizontalPadding, 0, 0, 8),
        child: Text('专辑作品', style: Theme.of(context).textTheme.titleSmall),
      ),
      Expanded(child: _albumGrid(artist.albums)),
    ],
  );

  Widget _detailHeader({
    required VoidCallback onBack,
    required String backLabel,
    required MusicTrack track,
    required String title,
    required String subtitle,
    required String detail,
    required String playLabel,
    required List<MusicTrack> tracks,
    bool artist = false,
  }) {
    final theme = Theme.of(context);
    final artwork = TrackArtwork(track: track, size: 72);
    return Padding(
      padding: EdgeInsets.fromLTRB(
        widget.horizontalPadding,
        0,
        widget.horizontalPadding,
        12,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          TextButton.icon(
            key: const ValueKey('collection-back'),
            onPressed: onBack,
            icon: const Icon(Icons.arrow_back, size: 18),
            label: Text(backLabel),
          ),
          const SizedBox(height: 4),
          Row(
            children: [
              artist ? ClipOval(child: artwork) : artwork,
              const SizedBox(width: 16),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      key: const ValueKey('collection-detail-title'),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.titleLarge?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      subtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      detail,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 16),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              FilledButton.icon(
                key: const ValueKey('collection-play-all'),
                onPressed: tracks.isEmpty ? null : () => widget.onPlay(tracks),
                icon: const Icon(Icons.play_arrow_rounded, size: 20),
                label: Text(playLabel),
              ),
              OutlinedButton.icon(
                key: const ValueKey('collection-queue-all'),
                onPressed: tracks.isEmpty
                    ? null
                    : () => widget.onQueueAll(tracks),
                icon: const Icon(Icons.queue_music, size: 20),
                label: const Text('全部入队'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _CollectionTile extends StatelessWidget {
  const _CollectionTile({
    super.key,
    required this.track,
    required this.title,
    required this.subtitle,
    required this.detail,
    required this.onTap,
    this.artist = false,
  });

  final MusicTrack track;
  final String title;
  final String subtitle;
  final String detail;
  final VoidCallback onTap;
  final bool artist;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final artwork = TrackArtwork(track: track, size: 64);
    return Material(
      color: Colors.transparent,
      borderRadius: BorderRadius.circular(AppTheme.cornerRadius),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(AppTheme.cornerRadius),
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Row(
            children: [
              artist ? ClipOval(child: artwork) : artwork,
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodyMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      subtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      detail,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Icon(
                Icons.chevron_right,
                size: 20,
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

int _disc(MusicTrack track) => track.discNumber > 0 ? track.discNumber : 1;

String _albumTitle(AlbumCollection album) =>
    album.isUnknownAlbum && album.folderLabel?.isNotEmpty == true
    ? '${album.title} · ${album.folderLabel}'
    : album.title;

String _duration(Duration duration, bool incomplete) {
  if (duration <= Duration.zero) return '时长未知';
  return incomplete
      ? '${formatDuration(duration)}（部分时长未知）'
      : formatDuration(duration);
}

final _whitespace = RegExp(r'\s+');
String _normalize(String value) =>
    value.trim().toLowerCase().replaceAll(_whitespace, ' ');

String _trackSearchText(MusicTrack track) =>
    '${track.displayTitle} ${track.displayArtist} ${track.displayAlbum} '
    '${track.albumArtist} ${track.fileName} ${track.genre}';

bool _matchesAlbum(AlbumCollection album, String query) =>
    query.isEmpty ||
    _normalize('${album.title} ${album.artistName} ${album.folderLabel ?? ''}')
        .contains(query) ||
    album.tracks.any(
      (track) => _normalize(_trackSearchText(track)).contains(query),
    );

bool _matchesArtist(ArtistCollection artist, String query) =>
    query.isEmpty ||
    _normalize(artist.name).contains(query) ||
    artist.tracks.any(
      (track) => _normalize(_trackSearchText(track)).contains(query),
    );
