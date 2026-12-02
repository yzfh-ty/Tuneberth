import 'package:flutter/material.dart';

import '../../../shared/widgets/empty_state.dart';
import '../../../shared/widgets/track_list_tile.dart';
import '../../playback/presentation/playback_coordinator.dart';
import '../domain/library_merge.dart';
import 'library_controller.dart';
import 'playlist_dialogs.dart';

class LibraryPage extends StatefulWidget {
  const LibraryPage({
    super.key,
    required this.libraryController,
    required this.playbackCoordinator,
    required this.onManageSources,
    required this.compact,
  });

  final LibraryController libraryController;
  final PlaybackCoordinator playbackCoordinator;
  final VoidCallback onManageSources;
  final bool compact;

  @override
  State<LibraryPage> createState() => _LibraryPageState();
}

class _LibraryPageState extends State<LibraryPage> {
  late final TextEditingController _searchController;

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
      ]),
      builder: (context, _) {
        final library = widget.libraryController;
        final playback = widget.playbackCoordinator;
        final horizontal = widget.compact ? 16.0 : 28.0;

        if (!library.hasAnyTracks && !library.isScanning) {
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
                  message: '连接 115 账号或添加本地音乐文件夹。',
                  actionLabel: '管理音乐来源',
                  onAction: widget.onManageSources,
                ),
              ),
            ],
          );
        }

        final tracks = library.tracks;
        final stats = library.mergeStats;

        return Column(
          children: [
            if (library.scanStatus != null)
              _StatusBanner(
                message: library.scanStatus!,
                isError: false,
                horizontalPadding: horizontal,
                onCancel: library.cancelScan,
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
                          onChanged: library.setSearchQuery,
                          decoration: InputDecoration(
                            hintText: '搜索歌曲、艺术家或专辑',
                            prefixIcon: const Icon(Icons.search, size: 20),
                            isDense: true,
                            suffixIcon: library.searchQuery.isEmpty
                                ? null
                                : IconButton(
                                    onPressed: () {
                                      _searchController.clear();
                                      library.setSearchQuery('');
                                    },
                                    icon: const Icon(Icons.close, size: 18),
                                  ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      IconButton(
                        onPressed: library.isScanning ? null : library.syncAll,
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
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      for (final filter in LibrarySourceFilter.values)
                        ChoiceChip(
                          label: Text(_filterLabel(filter)),
                          selected: library.sourceFilter == filter,
                          onSelected: (_) => library.setSourceFilter(filter),
                        ),
                      PopupMenuButton<LibrarySortOrder>(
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
                      if (tracks.isNotEmpty)
                        ActionChip(
                          avatar: const Icon(
                            Icons.play_arrow_rounded,
                            size: 18,
                          ),
                          label: Text('播放全部 (${tracks.length})'),
                          onPressed: () => playback.playQueue(tracks),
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
                ],
              ),
            ),
            Expanded(
              child: tracks.isEmpty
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
                        final track = tracks[index];
                        final isCurrent = playback.currentTrack?.id == track.id;
                        return TrackListTile(
                          track: track,
                          isCurrent: isCurrent,
                          isPlaying: isCurrent && playback.isPlaying,
                          isFavorite: library.isFavorite(track.id),
                          onTap: () =>
                              playback.playQueue(tracks, startIndex: index),
                          onToggleFavorite: () =>
                              library.toggleFavorite(track.id),
                          onAddToQueue: () {
                            playback.addToQueue(track);
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(
                                content: Text('已加入播放队列：${track.displayTitle}'),
                                duration: const Duration(seconds: 2),
                              ),
                            );
                          },
                          onAddToPlaylist: () => showAddToPlaylistDialog(
                            context,
                            libraryController: library,
                            track: track,
                          ),
                        );
                      },
                    ),
            ),
          ],
        );
      },
    );
  }

  static String _filterLabel(LibrarySourceFilter filter) {
    return switch (filter) {
      LibrarySourceFilter.all => '全部来源',
      LibrarySourceFilter.cloud115 => '115 网盘',
      LibrarySourceFilter.local => '本地',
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
