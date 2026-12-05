import 'package:flutter/material.dart';

import '../../../shared/widgets/empty_state.dart';
import '../../../shared/widgets/track_artwork.dart';
import '../../../shared/widgets/track_list_tile.dart';
import '../../library/domain/music_track.dart';
import '../../library/presentation/library_controller.dart';
import '../../library/presentation/playlist_dialogs.dart';
import '../../playback/presentation/playback_coordinator.dart';
import '../domain/offline_downloads.dart';
import '../domain/offline_download.dart';
import '../domain/offline_download_projection.dart';
import '../domain/offline_storage_budget.dart';

export '../domain/offline_storage_budget.dart' show formatOfflineBytes;

class OfflineDownloadsPage extends StatefulWidget {
  const OfflineDownloadsPage({
    super.key,
    required this.downloads,
    required this.playbackCoordinator,
    required this.libraryController,
    required this.onBrowseLibrary,
    required this.compact,
  });

  final OfflineDownloads? downloads;
  final PlaybackCoordinator playbackCoordinator;
  final LibraryController libraryController;
  final VoidCallback onBrowseLibrary;
  final bool compact;

  @override
  State<OfflineDownloadsPage> createState() => _OfflineDownloadsPageState();
}

class _OfflineDownloadsPageState extends State<OfflineDownloadsPage> {
  final _working = <String>{};
  final _search = TextEditingController();
  final _projection = OfflineDownloadProjection();
  final _localTracks = <String, (OfflineDownload, MusicTrack)>{};
  List<OfflineDownload>? _snapshot;
  OfflineEntryFilter _filter = OfflineEntryFilter.all;
  OfflineEntrySort _sort = OfflineEntrySort.original;
  int _completedCount = 0;
  int _completedBytes = 0;

  @override
  void initState() {
    super.initState();
    widget.downloads?.addListener(_downloadsChanged);
  }

  @override
  void didUpdateWidget(covariant OfflineDownloadsPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.downloads, widget.downloads)) {
      oldWidget.downloads?.removeListener(_downloadsChanged);
      widget.downloads?.addListener(_downloadsChanged);
      _snapshot = null;
      _localTracks.clear();
    }
  }

  void _downloadsChanged() => _snapshot = null;

  List<OfflineDownload> _entries(OfflineDownloads downloads) {
    if (_snapshot != null) return _snapshot!;
    final entries = downloads.entries;
    _completedCount = 0;
    _completedBytes = 0;
    for (final entry in entries) {
      if (entry.isComplete) {
        _completedCount++;
        _completedBytes += entry.receivedBytes;
      }
    }
    if (_localTracks.length > entries.length + 32) {
      final ids = entries.map((entry) => entry.id).toSet();
      _localTracks.removeWhere((id, _) => !ids.contains(id));
    }
    return _snapshot = entries;
  }

  List<OfflineDownload> _visibleEntries() => _projection.project(
    _entries(widget.downloads!),
    query: _search.text,
    filter: _filter,
    sort: _sort,
  );

  MusicTrack _localTrack(OfflineDownload entry) {
    final cached = _localTracks[entry.id];
    if (cached != null && identical(cached.$1, entry)) return cached.$2;
    final track = entry.localTrack;
    _localTracks[entry.id] = (entry, track);
    if (_localTracks.length > (_snapshot?.length ?? 0) + 32) {
      final ids = _snapshot!.map((item) => item.id).toSet();
      _localTracks.removeWhere((id, _) => !ids.contains(id));
    }
    return track;
  }

  void _playVisible({String? startId}) {
    final entries = _visibleEntries()
        .where((entry) => entry.isComplete)
        .toList();
    final index = startId == null
        ? 0
        : entries.indexWhere((entry) => entry.id == startId);
    if (entries.isEmpty || index < 0) return;
    widget.playbackCoordinator.playQueue([
      for (final entry in entries) _localTrack(entry),
    ], startIndex: index);
  }

  void _clearFilters() => setState(() {
    _search.clear();
    _filter = OfflineEntryFilter.all;
    _sort = OfflineEntrySort.original;
  });

  @override
  void dispose() {
    widget.downloads?.removeListener(_downloadsChanged);
    _search.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final downloads = widget.downloads;
    if (downloads == null) {
      return EmptyState(
        icon: Icons.offline_pin_outlined,
        title: '此会话未启用离线存储',
        message: '离线下载需要应用的本机存储。你仍可播放音乐库中的歌曲。',
        actionLabel: '查看音乐库',
        onAction: widget.onBrowseLibrary,
      );
    }
    return AnimatedBuilder(
      animation: Listenable.merge([
        downloads,
        widget.playbackCoordinator,
        widget.libraryController,
      ]),
      builder: (context, _) {
        final connection = downloads.connectionState;
        if (connection != OfflineConnectionState.ready) {
          return EmptyState(
            key: ValueKey('offline-downloads-state-${connection.name}'),
            icon: connection == OfflineConnectionState.initializing
                ? Icons.hourglass_top_rounded
                : Icons.cloud_off_outlined,
            title: switch (connection) {
              OfflineConnectionState.initializing => '正在连接离线存储',
              OfflineConnectionState.unavailable => '离线存储暂不可用',
              OfflineConnectionState.closed => '离线存储连接已关闭',
              OfflineConnectionState.ready => throw StateError(
                'Unexpected ready state',
              ),
            },
            message: connection == OfflineConnectionState.initializing
                ? '正在恢复下载列表，请稍候。你可以先回到音乐库。'
                : '原有下载记录已保留。请检查本机存储后重新启动应用，当前不会清空下载或重新添加任务。',
            actionLabel: '查看音乐库',
            onAction: widget.onBrowseLibrary,
          );
        }
        final allEntries = _entries(downloads);
        if (allEntries.isEmpty) {
          return EmptyState(
            icon: Icons.download_for_offline_outlined,
            title: '把想听的音乐留在本机',
            message: '在 115 歌曲的更多菜单中选择“下载到本机”。下载完成后，无网络也能播放，退出账号会保留副本。',
            actionLabel: '去音乐库下载',
            onAction: widget.onBrowseLibrary,
          );
        }
        final entries = _visibleEntries();
        final horizontal = widget.compact ? 16.0 : 28.0;
        final visibleCompleted = entries
            .where((entry) => entry.isComplete)
            .length;
        final theme = Theme.of(context);
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: EdgeInsets.fromLTRB(horizontal, 0, horizontal, 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Wrap(
                    spacing: 16,
                    runSpacing: 12,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text(
                        '已离线 $_completedCount 首 · ${formatOfflineBytes(_completedBytes)}',
                        key: const ValueKey('offline-storage-summary'),
                        style: theme.textTheme.titleSmall,
                      ),
                      if (visibleCompleted > 0)
                        FilledButton.icon(
                          key: const ValueKey('play-all-offline'),
                          onPressed: _playVisible,
                          icon: const Icon(Icons.play_arrow_rounded),
                          label: Text(
                            _search.text.trim().isEmpty &&
                                    _filter == OfflineEntryFilter.all
                                ? '播放全部'
                                : '播放筛选结果 ($visibleCompleted)',
                          ),
                        ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  Text(
                    '保存在本机，退出账号仍可播放。删除不影响网盘原文件。',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: 12),
                  _browseTools(),
                ],
              ),
            ),
            Expanded(
              child: entries.isEmpty
                  ? EmptyState(
                      icon: Icons.search_off,
                      title: '离线列表中没有匹配的歌曲',
                      message: '试试其他关键词或状态。',
                      actionLabel: '清除筛选',
                      onAction: _clearFilters,
                    )
                  : ListView.builder(
                      padding: EdgeInsets.fromLTRB(
                        horizontal - 8,
                        0,
                        horizontal - 8,
                        24,
                      ),
                      itemCount: entries.length,
                      itemBuilder: (context, index) {
                        final entry = entries[index];
                        return entry.isComplete
                            ? _completedTile(context, entry)
                            : _DownloadProgressTile(
                                key: ValueKey('download-${entry.id}'),
                                entry: entry,
                                working: _working.contains(entry.id),
                                onPause: () => _perform(
                                  entry.id,
                                  () => downloads.pause(entry.id),
                                ),
                                onResume: () => _perform(
                                  entry.id,
                                  () => downloads.resume(entry.id),
                                ),
                                onCancel: () => _perform(
                                  entry.id,
                                  () => downloads.cancel(entry.id),
                                ),
                                onRetry: () => _perform(
                                  entry.id,
                                  () => downloads.retry(entry.id),
                                ),
                                onRemove: () => _remove(entry),
                              );
                      },
                    ),
            ),
          ],
        );
      },
    );
  }

  Widget _browseTools() => LayoutBuilder(
    builder: (context, constraints) {
      final wide = constraints.maxWidth >= 720;
      final controlWidth = wide ? 148.0 : (constraints.maxWidth - 8) / 2;
      return Wrap(
        spacing: 8,
        runSpacing: 8,
        children: [
          SizedBox(
            width: wide ? constraints.maxWidth - 312 : constraints.maxWidth,
            child: TextField(
              key: const ValueKey('offline-search'),
              controller: _search,
              decoration: InputDecoration(
                isDense: true,
                hintText: '搜索歌曲、艺术家、专辑或文件名',
                prefixIcon: const Icon(Icons.search),
                suffixIcon: _search.text.isEmpty
                    ? null
                    : IconButton(
                        tooltip: '清空离线搜索',
                        onPressed: () => setState(_search.clear),
                        icon: const Icon(Icons.clear),
                      ),
              ),
              onChanged: (_) => setState(() {}),
            ),
          ),
          SizedBox(
            width: controlWidth,
            child: InputDecorator(
              decoration: const InputDecoration(labelText: '状态', isDense: true),
              child: DropdownButtonHideUnderline(
                child: DropdownButton<OfflineEntryFilter>(
                  key: const ValueKey('offline-status-filter'),
                  value: _filter,
                  isDense: true,
                  isExpanded: true,
                  items: [
                    for (final filter in OfflineEntryFilter.values)
                      DropdownMenuItem(
                        value: filter,
                        child: Text(filter.label),
                      ),
                  ],
                  onChanged: (value) {
                    if (value != null) setState(() => _filter = value);
                  },
                ),
              ),
            ),
          ),
          SizedBox(
            width: controlWidth,
            child: InputDecorator(
              decoration: const InputDecoration(labelText: '排序', isDense: true),
              child: DropdownButtonHideUnderline(
                child: DropdownButton<OfflineEntrySort>(
                  key: const ValueKey('offline-sort'),
                  value: _sort,
                  isDense: true,
                  isExpanded: true,
                  items: [
                    for (final sort in OfflineEntrySort.values)
                      DropdownMenuItem(value: sort, child: Text(sort.label)),
                  ],
                  onChanged: (value) {
                    if (value != null) setState(() => _sort = value);
                  },
                ),
              ),
            ),
          ),
        ],
      );
    },
  );

  Widget _completedTile(BuildContext context, OfflineDownload entry) {
    final track = _localTrack(entry);
    final playback = widget.playbackCoordinator;
    final library = widget.libraryController;
    final isCurrent =
        playback.currentTrack?.id == track.id ||
        (playback.currentTrack != null &&
            widget.downloads!.entryFor(playback.currentTrack!)?.id == entry.id);
    return TrackListTile(
      key: ValueKey('download-${entry.id}'),
      track: track,
      isCurrent: isCurrent,
      isPlaying: isCurrent && playback.isPlaying,
      isFavorite: library.isFavorite(track.id),
      onTap: () => _playVisible(startId: entry.id),
      onToggleFavorite: () => library.toggleFavorite(track.id),
      onAddToQueue: () => playback.addToQueue(track),
      onPlayNext: () => playback.playNext(track),
      onAddToPlaylist: () => showAddToPlaylistDialog(
        context,
        libraryController: library,
        track: track,
      ),
      onRemoveDownload: _working.contains(entry.id)
          ? null
          : () => _remove(entry),
    );
  }

  Future<void> _remove(OfflineDownload entry) async {
    if (_working.contains(entry.id) ||
        widget.downloads?.connectionState != OfflineConnectionState.ready) {
      return;
    }
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        scrollable: true,
        title: Text(entry.isComplete ? '删除离线副本？' : '移除下载记录？'),
        content: Text(
          entry.isComplete
              ? '“${entry.track.displayTitle}”将从本机删除，并从离线歌曲的收藏、歌单和播放队列中移除。网盘原文件会保留。'
              : '移除“${entry.track.displayTitle}”的下载记录和未完成文件。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('保留'),
          ),
          FilledButton(
            key: const ValueKey('confirm-remove-download'),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    await _perform(entry.id, () async {
      final downloads = widget.downloads!;
      final playback = widget.playbackCoordinator;
      final current = playback.currentTrack;
      if (current != null &&
          (current.id == entry.localTrack.id ||
              downloads.entryFor(current)?.id == entry.id)) {
        await playback.stop();
      }
      await downloads.remove(entry.id);
      for (var i = playback.queue.length - 1; i >= 0; i--) {
        if (playback.queue[i].id == entry.localTrack.id) {
          await playback.removeFromQueue(i);
        }
      }
    });
  }

  Future<void> _perform(String id, Future<void> Function() action) async {
    if (_working.contains(id) ||
        widget.downloads?.connectionState != OfflineConnectionState.ready) {
      return;
    }
    setState(() => _working.add(id));
    try {
      await action();
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('离线操作未完成，请检查账号或本机存储后重试。')));
      }
    } finally {
      if (mounted) setState(() => _working.remove(id));
    }
  }
}

class _DownloadProgressTile extends StatelessWidget {
  const _DownloadProgressTile({
    super.key,
    required this.entry,
    required this.working,
    required this.onPause,
    required this.onResume,
    required this.onCancel,
    required this.onRetry,
    required this.onRemove,
  });

  final OfflineDownload entry;
  final bool working;
  final VoidCallback onPause;
  final VoidCallback onResume;
  final VoidCallback onCancel;
  final VoidCallback onRetry;
  final VoidCallback onRemove;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final errorColor = theme.brightness == Brightness.light
        ? theme.colorScheme.onErrorContainer
        : theme.colorScheme.error;
    final status = switch (entry.status) {
      OfflineDownloadStatus.queued => '等待下载',
      OfflineDownloadStatus.downloading =>
        entry.totalBytes > 0
            ? '下载中 · ${formatOfflineBytes(entry.receivedBytes)} / ${formatOfflineBytes(entry.totalBytes)}'
            : '下载中 · ${formatOfflineBytes(entry.receivedBytes)}',
      OfflineDownloadStatus.verifying => '正在校验文件…',
      OfflineDownloadStatus.paused =>
        entry.totalBytes > 0
            ? '已暂停 · ${formatOfflineBytes(entry.receivedBytes)} / ${formatOfflineBytes(entry.totalBytes)}'
            : '已暂停 · 已下载 ${formatOfflineBytes(entry.receivedBytes)}',
      OfflineDownloadStatus.completed => '已离线',
      OfflineDownloadStatus.cancelled => '已取消',
      OfflineDownloadStatus.failed => '下载失败',
    };
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      child: Row(
        children: [
          TrackArtwork(track: entry.track, size: 44),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  entry.track.displayTitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    fontWeight: FontWeight.w500,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  '${entry.track.displayArtist} · $status',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: entry.status == OfflineDownloadStatus.failed
                        ? errorColor
                        : theme.colorScheme.onSurfaceVariant,
                  ),
                ),
                if (entry.status == OfflineDownloadStatus.failed &&
                    entry.errorMessage != null) ...[
                  const SizedBox(height: 4),
                  Text(
                    entry.errorMessage!,
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: errorColor,
                    ),
                  ),
                ],
                if (entry.status == OfflineDownloadStatus.downloading ||
                    entry.status == OfflineDownloadStatus.verifying ||
                    (entry.isPaused && entry.progress != null)) ...[
                  const SizedBox(height: 8),
                  LinearProgressIndicator(
                    value: entry.status == OfflineDownloadStatus.verifying
                        ? null
                        : entry.progress,
                    minHeight: 3,
                    semanticsLabel: status,
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(width: 4),
          if (entry.isActive) ...[
            IconButton(
              key: ValueKey('pause-download-${entry.id}'),
              onPressed: working ? null : onPause,
              tooltip: '暂停下载',
              icon: const Icon(Icons.pause),
            ),
            IconButton(
              key: ValueKey('cancel-download-${entry.id}'),
              onPressed: working ? null : onCancel,
              tooltip: '取消下载',
              icon: const Icon(Icons.close),
            ),
          ] else if (entry.isPaused) ...[
            IconButton(
              key: ValueKey('resume-download-${entry.id}'),
              onPressed: working ? null : onResume,
              tooltip: '继续下载',
              icon: const Icon(Icons.play_arrow_rounded),
            ),
            PopupMenuButton<String>(
              key: ValueKey('paused-download-actions-${entry.id}'),
              tooltip: '更多下载操作',
              enabled: !working,
              onSelected: (value) {
                if (value == 'cancel') {
                  onCancel();
                } else if (value == 'remove') {
                  onRemove();
                }
              },
              itemBuilder: (context) => [
                PopupMenuItem(
                  key: ValueKey('cancel-download-${entry.id}'),
                  value: 'cancel',
                  child: const Text('取消下载'),
                ),
                PopupMenuItem(
                  key: ValueKey('remove-download-${entry.id}'),
                  value: 'remove',
                  child: const Text('移除下载记录'),
                ),
              ],
            ),
          ] else ...[
            IconButton(
              key: ValueKey('retry-download-${entry.id}'),
              onPressed: working ? null : onRetry,
              tooltip: '重试下载',
              icon: const Icon(Icons.refresh),
            ),
            IconButton(
              key: ValueKey('remove-download-${entry.id}'),
              onPressed: working ? null : onRemove,
              tooltip: '移除下载记录',
              icon: const Icon(Icons.delete_outline),
            ),
          ],
        ],
      ),
    );
  }
}
