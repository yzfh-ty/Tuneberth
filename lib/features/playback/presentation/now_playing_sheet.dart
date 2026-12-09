import 'package:flutter/material.dart';

import '../../../app/app_theme.dart';
import '../../../shared/widgets/track_artwork.dart';
import '../../../shared/widgets/track_list_tile.dart';
import '../../library/presentation/library_controller.dart';
import '../domain/playback_engine.dart';
import 'playback_coordinator.dart';
import 'playback_audio_action.dart';
import 'playback_failure_notice.dart';
import 'synced_lyrics_view.dart';

Future<void> showNowPlayingSheet(
  BuildContext context, {
  required PlaybackCoordinator coordinator,
  required LibraryController libraryController,
  VoidCallback? onManageSources,
  int initialTab = 0,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    backgroundColor: Theme.of(context).scaffoldBackgroundColor,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
    ),
    builder: (sheetContext) => FractionallySizedBox(
      heightFactor: 0.88,
      child: ScaffoldMessenger(
        child: Scaffold(
          backgroundColor: Colors.transparent,
          body: NowPlayingSheet(
            coordinator: coordinator,
            libraryController: libraryController,
            onManageSources: onManageSources == null
                ? null
                : () {
                    Navigator.of(sheetContext).pop();
                    onManageSources();
                  },
            initialTab: initialTab,
          ),
        ),
      ),
    ),
  );
}

class NowPlayingSheet extends StatefulWidget {
  const NowPlayingSheet({
    super.key,
    required this.coordinator,
    required this.libraryController,
    this.onManageSources,
    this.initialTab = 0,
  });

  final PlaybackCoordinator coordinator;
  final LibraryController libraryController;
  final VoidCallback? onManageSources;
  final int initialTab;

  @override
  State<NowPlayingSheet> createState() => _NowPlayingSheetState();
}

class _NowPlayingSheetState extends State<NowPlayingSheet> {
  late int _tabIndex = widget.initialTab;
  double? _draggingSeconds;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return AnimatedBuilder(
      animation: Listenable.merge([
        widget.coordinator,
        widget.libraryController,
      ]),
      builder: (context, _) {
        final playback = widget.coordinator;
        final track = playback.currentTrack;
        final totalMs = playback.duration.inMilliseconds;
        final currentMs = _draggingSeconds != null
            ? (_draggingSeconds! * 1000).round()
            : playback.position.inMilliseconds.clamp(
                0,
                totalMs > 0 ? totalMs : 0,
              );

        return Padding(
          padding: const EdgeInsets.fromLTRB(20, 12, 20, 20),
          child: Column(
            children: [
              Container(
                width: 40,
                height: 4,
                decoration: BoxDecoration(
                  color: theme.colorScheme.outlineVariant,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  Expanded(
                    child: SegmentedButton<int>(
                      showSelectedIcon: false,
                      segments: const [
                        ButtonSegment(value: 0, label: Text('正在播放')),
                        ButtonSegment(value: 1, label: Text('歌词')),
                        ButtonSegment(value: 2, label: Text('播放队列')),
                      ],
                      selected: {_tabIndex},
                      onSelectionChanged: (set) {
                        setState(() => _tabIndex = set.first);
                      },
                    ),
                  ),
                  IconButton(
                    onPressed: () => Navigator.of(context).pop(),
                    tooltip: '关闭',
                    icon: const Icon(Icons.keyboard_arrow_down),
                  ),
                ],
              ),
              const SizedBox(height: 16),
              Expanded(
                child: switch (_tabIndex) {
                  0 => _buildOverviewTab(
                    context,
                    playback: playback,
                    totalMs: totalMs,
                    currentMs: currentMs,
                  ),
                  1 => _buildLyricsTab(context, playback),
                  _ => _buildQueueTab(context, playback),
                },
              ),
              if (track != null && _tabIndex != 0) ...[
                const Divider(height: 24),
                _buildCompactTransport(context, playback),
              ],
            ],
          ),
        );
      },
    );
  }

  Widget _buildOverviewTab(
    BuildContext context, {
    required PlaybackCoordinator playback,
    required int totalMs,
    required int currentMs,
  }) {
    final theme = Theme.of(context);
    final track = playback.currentTrack;
    if (track == null) {
      return const Center(child: Text('当前没有正在播放的歌曲'));
    }

    final isFav = widget.libraryController.isFavorite(track.id);
    final maxSeconds = totalMs > 0 ? totalMs / 1000.0 : 1.0;
    final valueSeconds = totalMs > 0
        ? (currentMs / 1000.0).clamp(0.0, maxSeconds)
        : 0.0;

    return SingleChildScrollView(
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 480),
          child: Column(
            children: [
              const SizedBox(height: 8),
              TrackArtwork(track: track, size: 220, borderRadius: 16),
              const SizedBox(height: 24),
              Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          track.displayTitle,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.titleLarge?.copyWith(
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          [
                            track.displayArtist,
                            if (track.album.trim().isNotEmpty) track.album,
                          ].join(' · '),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodyMedium?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    onPressed: track.isTemporary
                        ? null
                        : () =>
                              widget.libraryController.toggleFavorite(track.id),
                    tooltip: track.isTemporary
                        ? '临时文件未加入曲库，无法收藏'
                        : isFav
                        ? '取消收藏'
                        : '收藏',
                    icon: Icon(
                      isFav ? Icons.favorite : Icons.favorite_border,
                      color: isFav ? theme.colorScheme.error : null,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              if (playback.playbackFailure != null)
                Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: PlaybackFailureNotice(
                    failure: playback.playbackFailure!,
                    onRetry: playback.play,
                    onManageSources: widget.onManageSources,
                    onSkip: playback.canGoNext ? playback.next : null,
                  ),
                )
              else if (playback.errorMessage != null)
                Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: Text(
                    playback.errorMessage!,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.error,
                    ),
                  ),
                ),
              Slider(
                value: valueSeconds,
                max: maxSeconds,
                onChanged: totalMs > 0
                    ? (v) => setState(() => _draggingSeconds = v)
                    : null,
                onChangeEnd: totalMs > 0
                    ? (v) {
                        setState(() => _draggingSeconds = null);
                        playback.seek(
                          Duration(milliseconds: (v * 1000).round()),
                        );
                      }
                    : null,
              ),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(
                    formatDuration(Duration(milliseconds: currentMs)),
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                  Text(
                    '${track.needsRelink
                        ? '待重新关联'
                        : track.isTemporary
                        ? '临时文件'
                        : track.isCloud
                        ? '115 网盘'
                        : '本地'} · ${track.formatBadge}',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                  Text(
                    formatDuration(playback.duration),
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 16),
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  IconButton(
                    onPressed: playback.cyclePlaybackMode,
                    tooltip: playback.mode.label,
                    icon: Icon(_modeIcon(playback.mode)),
                  ),
                  const SizedBox(width: 12),
                  IconButton(
                    onPressed: playback.canGoPrevious
                        ? playback.previous
                        : null,
                    iconSize: 32,
                    tooltip: '上一首',
                    icon: const Icon(Icons.skip_previous_rounded),
                  ),
                  const SizedBox(width: 12),
                  FilledButton(
                    onPressed: playback.togglePlayPause,
                    style: FilledButton.styleFrom(
                      shape: const CircleBorder(),
                      padding: const EdgeInsets.all(16),
                    ),
                    child: playback.isLoading
                        ? const SizedBox(
                            width: 24,
                            height: 24,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : Icon(
                            playback.isPlaying
                                ? Icons.pause_rounded
                                : Icons.play_arrow_rounded,
                            size: 32,
                          ),
                  ),
                  const SizedBox(width: 12),
                  IconButton(
                    onPressed: playback.canGoNext ? playback.next : null,
                    iconSize: 32,
                    tooltip: '下一首',
                    icon: const Icon(Icons.skip_next_rounded),
                  ),
                  const SizedBox(width: 12),
                  IconButton(
                    onPressed: () => runPlaybackAudioAction(
                      context,
                      playback,
                      playback.toggleMute,
                    ),
                    tooltip: playback.muted ? '取消静音' : '静音',
                    icon: Icon(
                      playback.muted || playback.volume == 0
                          ? Icons.volume_off_outlined
                          : Icons.volume_up_outlined,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              if (playback.supportsPlaybackRate)
                _buildPlaybackRateControl(context, playback),
              PopupMenuButton<int>(
                key: const ValueKey('sleep-timer-menu'),
                tooltip: '睡眠定时',
                onSelected: (minutes) => playback.setSleepTimer(
                  after: minutes > 0 ? Duration(minutes: minutes) : null,
                  afterCurrentTrack: minutes == -1,
                ),
                itemBuilder: (_) => const [
                  PopupMenuItem(value: 15, child: Text('15 分钟后暂停')),
                  PopupMenuItem(value: 30, child: Text('30 分钟后暂停')),
                  PopupMenuItem(value: 60, child: Text('60 分钟后暂停')),
                  PopupMenuItem(value: -1, child: Text('播完当前歌曲')),
                  PopupMenuItem(value: 0, child: Text('取消定时')),
                ],
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 12,
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(Icons.bedtime_outlined, size: 18),
                      const SizedBox(width: 8),
                      Text(
                        playback.sleepAfterCurrentTrack
                            ? '播完当前歌曲后暂停'
                            : playback.sleepDeadline == null
                            ? '睡眠定时'
                            : '${TimeOfDay.fromDateTime(playback.sleepDeadline!).format(context)} 暂停',
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildPlaybackRateControl(
    BuildContext context,
    PlaybackCoordinator playback,
  ) {
    final theme = Theme.of(context);
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        PopupMenuButton<double>(
          key: const ValueKey('playback-rate-menu'),
          tooltip: '播放倍速（保持音调）',
          initialValue: playback.playbackRate,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(AppTheme.cornerRadius),
          ),
          onSelected: (rate) async {
            try {
              await playback.setPlaybackRate(rate);
            } catch (_) {
              if (!context.mounted) return;
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(content: Text(playback.playbackRateError ?? '倍速设置失败')),
              );
            }
          },
          itemBuilder: (_) => [
            for (final rate in PlaybackRates.options)
              CheckedPopupMenuItem<double>(
                value: rate,
                checked: rate == playback.playbackRate,
                child: Text(
                  '${_formatRate(rate)}×${rate == 1 ? ' · 正常速度' : ''}',
                ),
              ),
          ],
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(Icons.speed_outlined, size: 18),
                const SizedBox(width: 8),
                AnimatedSwitcher(
                  duration: AppTheme.transitionDuration,
                  child: Text(
                    '${_formatRate(playback.playbackRate)}× 播放速度',
                    key: ValueKey(playback.playbackRate),
                  ),
                ),
                if (playback.isUpdatingPlaybackRate) ...[
                  const SizedBox(width: 8),
                  const SizedBox(
                    width: 14,
                    height: 14,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                ],
              ],
            ),
          ),
        ),
        if (playback.playbackRateError != null)
          Text(
            playback.playbackRateError!,
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.error,
            ),
          ),
      ],
    );
  }

  static String _formatRate(double rate) =>
      rate.toStringAsFixed(2).replaceFirst(RegExp(r'\.?0+$'), '');

  Widget _buildLyricsTab(BuildContext context, PlaybackCoordinator playback) {
    final theme = Theme.of(context);
    final lyrics = playback.lyrics;
    if (lyrics.isEmpty) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.lyrics_outlined,
              size: 40,
              color: theme.colorScheme.onSurfaceVariant,
            ),
            const SizedBox(height: 12),
            Text('暂无歌词', style: theme.textTheme.titleMedium),
            const SizedBox(height: 4),
            Text(
              '支持内嵌歌词以及与音频同名的 .lrc 文件',
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      );
    }

    return SyncedLyricsView(
      key: ValueKey('lyrics-${playback.currentTrack?.id}'),
      playback: playback,
    );
  }

  Widget _buildQueueTab(BuildContext context, PlaybackCoordinator playback) {
    final queue = playback.queue;
    if (queue.isEmpty) {
      return const Center(child: Text('播放队列为空'));
    }

    return Column(
      children: [
        Row(
          children: [
            Text(
              '共 ${queue.length} 首歌曲',
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
            const Spacer(),
            TextButton(
              onPressed: playback.clearQueue,
              child: const Text('清空队列'),
            ),
          ],
        ),
        Expanded(
          child: ReorderableListView.builder(
            buildDefaultDragHandles: false,
            onReorderItem: (oldIndex, newIndex) => playback.reorderQueue(
              oldIndex,
              newIndex > oldIndex ? newIndex + 1 : newIndex,
            ),
            itemCount: queue.length,
            itemBuilder: (context, index) {
              final track = queue[index];
              final isCurrent = index == playback.queueIndex;
              return ListTile(
                key: ValueKey('queue-$index-${track.id}'),
                selected: isCurrent,
                selectedTileColor: Theme.of(context)
                    .colorScheme
                    .surfaceContainer,
                leading: TrackArtwork(track: track, size: 40),
                title: Text(
                  track.displayTitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: isCurrent
                      ? const TextStyle(fontWeight: FontWeight.w700)
                      : null,
                ),
                subtitle: Text(
                  track.displayArtist,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    PopupMenuButton<String>(
                      tooltip: '队列操作',
                      onSelected: (value) {
                        switch (value) {
                          case 'next':
                            playback.playNext(track);
                          case 'up':
                            playback.reorderQueue(index, index - 1);
                          case 'down':
                            playback.reorderQueue(index, index + 2);
                          case 'remove':
                            playback.removeFromQueue(index);
                        }
                      },
                      itemBuilder: (_) => [
                        if (!isCurrent)
                          const PopupMenuItem(
                            value: 'next',
                            child: Text('下一首播放'),
                          ),
                        if (index > 0)
                          const PopupMenuItem(value: 'up', child: Text('上移')),
                        if (index < queue.length - 1)
                          const PopupMenuItem(value: 'down', child: Text('下移')),
                        const PopupMenuItem(
                          value: 'remove',
                          child: Text('移出队列'),
                        ),
                      ],
                    ),
                    ReorderableDragStartListener(
                      index: index,
                      child: const Tooltip(
                        message: '拖动排序',
                        child: Padding(
                          padding: EdgeInsets.all(12),
                          child: Icon(Icons.drag_handle, size: 20),
                        ),
                      ),
                    ),
                  ],
                ),
                onTap: () => playback.playQueueIndex(index),
              );
            },
          ),
        ),
      ],
    );
  }

  Widget _buildCompactTransport(
    BuildContext context,
    PlaybackCoordinator playback,
  ) {
    final track = playback.currentTrack!;
    return Row(
      children: [
        TrackArtwork(track: track, size: 40),
        const SizedBox(width: 12),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                track.displayTitle,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              Text(
                track.displayArtist,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
        IconButton(
          onPressed: playback.canGoPrevious ? playback.previous : null,
          tooltip: '上一首',
          icon: const Icon(Icons.skip_previous_rounded),
        ),
        IconButton(
          onPressed: playback.togglePlayPause,
          tooltip: playback.isPlaying ? '暂停' : '播放',
          icon: Icon(
            playback.isPlaying ? Icons.pause_rounded : Icons.play_arrow_rounded,
          ),
        ),
        IconButton(
          onPressed: playback.canGoNext ? playback.next : null,
          tooltip: '下一首',
          icon: const Icon(Icons.skip_next_rounded),
        ),
      ],
    );
  }

  static IconData _modeIcon(PlaybackMode mode) {
    return switch (mode) {
      PlaybackMode.sequence => Icons.arrow_right_alt_rounded,
      PlaybackMode.repeatAll => Icons.repeat_rounded,
      PlaybackMode.repeatOne => Icons.repeat_one_rounded,
      PlaybackMode.shuffle ||
      PlaybackMode.shuffleOnce ||
      PlaybackMode.shuffleRepeatOne => Icons.shuffle_rounded,
    };
  }
}
