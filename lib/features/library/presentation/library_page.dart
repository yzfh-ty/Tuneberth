import 'package:flutter/material.dart';

import '../../../shared/widgets/empty_state.dart';
import '../../../shared/widgets/track_list_tile.dart';
import '../../offline/domain/offline_downloads.dart';
import '../../offline/presentation/offline_download_action.dart';
import '../../playback/presentation/playback_coordinator.dart';
import '../../playback/presentation/playback_history_sheet.dart';
import '../data/local_audio_file_import.dart';
import '../domain/library_collections.dart';
import '../domain/library_merge.dart';
import '../domain/music_track.dart';
import 'imported_audio_removal_dialog.dart';
import 'library_controller.dart';
import 'library_collections_view.dart';
import 'playlist_dialogs.dart';
import 'restored_media_relink_panel.dart';
import 'track_batch_bar.dart';
import 'track_metadata_editor.dart';

class LibraryPage extends StatefulWidget {
  const LibraryPage({
    super.key,
    required this.libraryController,
    required this.playbackCoordinator,
    required this.onManageSources,
    required this.compact,
    this.downloads,
    this.onOpenAudio,
    this.openingAudio = false,
  });

  final LibraryController libraryController;
  final PlaybackCoordinator playbackCoordinator;
  final VoidCallback onManageSources;
  final bool compact;
  final OfflineDownloads? downloads;
  final VoidCallback? onOpenAudio;
  final bool openingAudio;

  @override
  State<LibraryPage> createState() => _LibraryPageState();
}

class _LibraryPageState extends State<LibraryPage> {
  late final TextEditingController _searchController;
  LibraryBrowseMode _browseMode = LibraryBrowseMode.songs;
  LibraryCollections? _collections;
  LibraryController? _collectionsLibrary;
  int _collectionsRevision = -1;
  LibrarySourceFilter? _collectionsSource;
  final _selection = TrackSelection();
  bool _selectionBusy = false;

  LibraryCollections _collectionsFor(LibraryController library) {
    if (_collections == null ||
        _collectionsLibrary != library ||
        _collectionsRevision != library.tracksRevision ||
        _collectionsSource != library.sourceFilter) {
      _collections = LibraryCollections.fromTracks(
        LibraryMerge.merge(
          library.rawTracks,
          sourceFilter: library.sourceFilter,
          metadataOverrides: library.metadataOverrides,
        ).tracks,
      );
      _collectionsLibrary = library;
      _collectionsRevision = library.tracksRevision;
      _collectionsSource = library.sourceFilter;
    }
    return _collections!;
  }

  @override
  void initState() {
    super.initState();
    _searchController = TextEditingController(
      text: widget.libraryController.searchQuery,
    );
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: Listenable.merge([
        widget.libraryController,
        widget.playbackCoordinator,
        widget.downloads,
      ]),
      builder: (context, _) {
        final library = widget.libraryController;
        final playback = widget.playbackCoordinator;
        final horizontal = widget.compact ? 16.0 : 28.0;

        if (!library.hasAnyTracks && !library.isScanning) {
          _selection.clear();
          // The removed batch bar cannot report completion to this page.
          _selectionBusy = false;
          return Column(
            children: [
              if (library.errorMessage != null)
                _StatusBanner(
                  message: library.errorMessage!,
                  isError: true,
                  horizontalPadding: horizontal,
                ),
              Expanded(
                child: EmptyState(
                  icon: Icons.library_music_outlined,
                  title: '你的音乐库还没有歌曲',
                  message: '打开音频文件、添加本地文件夹，或连接 115 账号。',
                  actionLabel: widget.onOpenAudio == null
                      ? '管理音乐来源'
                      : widget.openingAudio
                      ? '正在打开音频…'
                      : '打开音频文件',
                  onAction: widget.onOpenAudio == null
                      ? widget.onManageSources
                      : widget.openingAudio
                      ? null
                      : widget.onOpenAudio,
                  secondaryActionLabel: widget.onOpenAudio == null
                      ? null
                      : '管理音乐来源',
                  onSecondaryAction: widget.onManageSources,
                ),
              ),
            ],
          );
        }

        final tracks = library.tracks;
        _selection.reconcile(tracks);
        final stats = library.mergeStats;
        final collections = _browseMode == LibraryBrowseMode.songs
            ? null
            : _collectionsFor(library);

        return NestedScrollView(
          headerSliverBuilder: (context, innerBoxIsScrolled) => [
            SliverToBoxAdapter(
              child: Column(
                children: [
                  if (library.scanStatus != null)
                    _StatusBanner(
                      message: library.scanStatus!,
                      isError: false,
                      horizontalPadding: horizontal,
                      onCancel: library.cancelScan,
                    ),
                  if (library.restoredTracks.isNotEmpty)
                    Padding(
                      padding: EdgeInsets.fromLTRB(
                        horizontal,
                        0,
                        horizontal,
                        12,
                      ),
                      child: RestoredMediaRelinkPanel(
                        library: library,
                        playback: playback,
                      ),
                    ),
                  if (library.errorMessage != null)
                    _StatusBanner(
                      message: library.errorMessage!,
                      isError: true,
                      horizontalPadding: horizontal,
                    ),
                  Padding(
                    padding: EdgeInsets.fromLTRB(horizontal, 0, horizontal, 12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Expanded(
                              child: TextField(
                                key: const ValueKey('library-search-field'),
                                controller: _searchController,
                                enabled: !_selectionBusy,
                                onChanged: library.setSearchQuery,
                                decoration: InputDecoration(
                                  hintText: '搜索歌曲、艺术家或专辑',
                                  prefixIcon: const Icon(
                                    Icons.search,
                                    size: 20,
                                  ),
                                  isDense: true,
                                  suffixIcon: library.searchQuery.isEmpty
                                      ? null
                                      : IconButton(
                                          onPressed: _selectionBusy
                                              ? null
                                              : () {
                                                  _searchController.clear();
                                                  library.setSearchQuery('');
                                                },
                                          icon: const Icon(
                                            Icons.close,
                                            size: 18,
                                          ),
                                        ),
                                ),
                              ),
                            ),
                            const SizedBox(width: 8),
                            IconButton(
                              tooltip: '最近播放',
                              onPressed: _selectionBusy
                                  ? null
                                  : () =>
                                        showPlaybackHistory(context, playback),
                              icon: const Icon(Icons.history),
                            ),
                            IconButton(
                              onPressed: library.isScanning || _selectionBusy
                                  ? null
                                  : library.syncAll,
                              tooltip: '刷新曲库',
                              icon: library.isScanning
                                  ? const SizedBox(
                                      width: 18,
                                      height: 18,
                                      child: CircularProgressIndicator(
                                        strokeWidth: 2,
                                      ),
                                    )
                                  : const Icon(Icons.refresh),
                            ),
                          ],
                        ),
                        const SizedBox(height: 10),
                        SizedBox(
                          width: widget.compact ? double.infinity : 360,
                          child: SegmentedButton<LibraryBrowseMode>(
                            key: const ValueKey('library-browse-modes'),
                            showSelectedIcon: false,
                            segments: const [
                              ButtonSegment(
                                value: LibraryBrowseMode.songs,
                                icon: Icon(Icons.music_note_outlined, size: 18),
                                label: Text('歌曲'),
                              ),
                              ButtonSegment(
                                value: LibraryBrowseMode.albums,
                                icon: Icon(Icons.album_outlined, size: 18),
                                label: Text('专辑'),
                              ),
                              ButtonSegment(
                                value: LibraryBrowseMode.artists,
                                icon: Icon(Icons.person_outline, size: 18),
                                label: Text('艺术家'),
                              ),
                            ],
                            selected: {_browseMode},
                            onSelectionChanged: _selectionBusy
                                ? null
                                : (selection) => setState(() {
                                    _selection.clear();
                                    _selectionBusy = false;
                                    _browseMode = selection.single;
                                  }),
                          ),
                        ),
                        const SizedBox(height: 10),
                        Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            for (final filter in LibrarySourceFilter.values)
                              ChoiceChip(
                                label: Text(_filterLabel(filter)),
                                selected: library.sourceFilter == filter,
                                onSelected: _selectionBusy
                                    ? null
                                    : (_) => library.setSourceFilter(filter),
                              ),
                            if (_browseMode == LibraryBrowseMode.songs)
                              PopupMenuButton<LibrarySortOrder>(
                                enabled: !_selectionBusy,
                                tooltip: '排序方式',
                                onSelected: library.setSortOrder,
                                itemBuilder: (_) => [
                                  for (final order in LibrarySortOrder.values)
                                    PopupMenuItem(
                                      value: order,
                                      child: Text(_sortLabel(order)),
                                    ),
                                ],
                                child: Chip(
                                  avatar: const Icon(Icons.sort, size: 16),
                                  label: Text(_sortLabel(library.sortOrder)),
                                ),
                              ),
                            if (_browseMode == LibraryBrowseMode.songs &&
                                tracks.isNotEmpty &&
                                !_selection.active)
                              ActionChip(
                                avatar: const Icon(
                                  Icons.play_arrow_rounded,
                                  size: 18,
                                ),
                                label: Text('播放全部 (${tracks.length})'),
                                onPressed: () => playback.playQueue(tracks),
                              ),
                            if (_browseMode == LibraryBrowseMode.songs &&
                                !_selection.active)
                              ActionChip(
                                key: const ValueKey('library-select-tracks'),
                                avatar: const Icon(Icons.checklist, size: 18),
                                label: const Text('选择'),
                                onPressed: () =>
                                    setState(() => _selection.active = true),
                              ),
                            if (stats.duplicateCount > 0)
                              Text(
                                '已合并 ${stats.duplicateCount} 首重复曲目',
                                style: Theme.of(context).textTheme.bodySmall
                                    ?.copyWith(
                                      color: Theme.of(context)
                                          .colorScheme
                                          .onSurfaceVariant,
                                    ),
                              ),
                          ],
                        ),
                        if (_browseMode == LibraryBrowseMode.songs &&
                            _selection.active) ...[
                          const SizedBox(height: 8),
                          TrackBatchBar(
                            tracks: _selection.selected(tracks),
                            visibleCount: tracks.length,
                            library: library,
                            playback: playback,
                            downloads: widget.downloads,
                            onSelectAll: () =>
                                setState(() => _selection.selectAll(tracks)),
                            onClose: () => setState(_selection.clear),
                            onCompleted: () => setState(_selection.clear),
                            onBusyChanged: (busy) {
                              if (mounted) {
                                setState(() => _selectionBusy = busy);
                              }
                            },
                          ),
                        ],
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ],
          body: collections != null
              ? LibraryCollectionsView(
                  key: ValueKey(
                    'library-collections-${library.sourceFilter.name}',
                  ),
                  collections: collections,
                  mode: _browseMode,
                  query: library.searchQuery,
                  horizontalPadding: horizontal,
                  trackBuilder: _trackTile,
                  onPlay: playback.playQueue,
                  onQueueAll: (items) {
                    final before = playback.queue.length;
                    playback.addTracksToQueue(items);
                    final added = playback.queue.length - before;
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(
                        content: Text(
                          added == 0 ? '这些歌曲已在播放队列中' : '已加入 $added 首到播放队列',
                        ),
                        duration: const Duration(seconds: 2),
                      ),
                    );
                  },
                  onClearFilters: () {
                    _searchController.clear();
                    library.setSearchQuery('');
                    library.setSourceFilter(LibrarySourceFilter.all);
                  },
                )
              : tracks.isEmpty
              ? EmptyState(
                  icon: Icons.search_off_outlined,
                  title: '没有匹配的歌曲',
                  message: '尝试更换关键词或切换来源筛选。',
                  actionLabel: '清空筛选',
                  onAction: () {
                    _searchController.clear();
                    library.setSearchQuery('');
                    library.setSourceFilter(LibrarySourceFilter.all);
                  },
                )
              : ListView.builder(
                  padding: EdgeInsets.fromLTRB(
                    horizontal - 8,
                    0,
                    horizontal - 8,
                    24,
                  ),
                  itemCount: tracks.length,
                  itemBuilder: (context, index) {
                    return _trackTile(tracks[index], tracks, index);
                  },
                ),
        );
      },
    );
  }

  Widget _trackTile(MusicTrack track, List<MusicTrack> tracks, int index) {
    final library = widget.libraryController;
    final playback = widget.playbackCoordinator;
    final isCurrent = playback.currentTrack?.id == track.id;
    return TrackListTile(
      key: ValueKey('library-track-${track.id}'),
      track: track,
      onEditMetadata: () =>
          showTrackMetadataEditor(context, library: library, track: track),
      editMetadataEnabled: library.canEditMetadata(track),
      isCurrent: isCurrent,
      isPlaying: isCurrent && playback.isPlaying,
      isFavorite: library.isFavorite(track.id),
      selected: _browseMode == LibraryBrowseMode.songs && _selection.active
          ? _selection.ids.contains(track.id)
          : null,
      onSelect: _browseMode != LibraryBrowseMode.songs || _selectionBusy
          ? null
          : () => setState(() => _selection.toggle(track.id)),
      onTap: () => playback.playQueue(tracks, startIndex: index),
      onToggleFavorite: () => library.toggleFavorite(track.id),
      onAddToQueue: () {
        playback.addToQueue(track);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('已加入播放队列：${track.displayTitle}'),
            duration: const Duration(seconds: 2),
          ),
        );
      },
      onPlayNext: () => playback.playNext(track),
      onRemoveFromLibrary: LocalAudioFileImport.isStandalone(track)
          ? () => showRemoveImportedAudioDialog(
              context,
              library: library,
              playback: playback,
              tracks: [track],
            )
          : null,
      downloadLabel: offlineDownloadLabel(widget.downloads, track),
      onDownload: offlineDownloadCallback(context, widget.downloads, track),
      onAddToPlaylist: () => showAddToPlaylistDialog(
        context,
        libraryController: library,
        track: track,
      ),
    );
  }

  static String _filterLabel(LibrarySourceFilter filter) {
    return switch (filter) {
      LibrarySourceFilter.all => '全部来源',
      LibrarySourceFilter.cloud115 => '115 网盘',
      LibrarySourceFilter.local => '本地',
      LibrarySourceFilter.unresolved => '待重新关联',
    };
  }

  static String _sortLabel(LibrarySortOrder order) {
    return switch (order) {
      LibrarySortOrder.title => '按标题',
      LibrarySortOrder.artist => '按艺术家',
      LibrarySortOrder.album => '按专辑',
      LibrarySortOrder.recent => '最近更新',
    };
  }
}

class _StatusBanner extends StatelessWidget {
  const _StatusBanner({
    required this.message,
    required this.isError,
    required this.horizontalPadding,
    this.onCancel,
  });

  final String message;
  final bool isError;
  final double horizontalPadding;
  final VoidCallback? onCancel;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: EdgeInsets.fromLTRB(horizontalPadding, 0, horizontalPadding, 12),
      child: Material(
        color: isError
            ? theme.colorScheme.error.withValues(alpha: 0.12)
            : theme.colorScheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(10),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          child: Row(
            children: [
              if (isError)
                Icon(
                  Icons.error_outline,
                  size: 18,
                  color: theme.colorScheme.error,
                )
              else
                const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  message,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: isError ? theme.colorScheme.error : null,
                  ),
                ),
              ),
              if (onCancel != null)
                TextButton(onPressed: onCancel, child: const Text('取消')),
            ],
          ),
        ),
      ),
    );
  }
}
