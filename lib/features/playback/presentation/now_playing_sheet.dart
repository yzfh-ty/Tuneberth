import 'package:flutter/material.dart';

import '../../../app/app_theme.dart';
import '../../../shared/widgets/track_artwork.dart';
import '../../../shared/widgets/track_list_tile.dart';
import '../../library/presentation/library_controller.dart';
import 'playback_coordinator.dart';

Future<void> showNowPlayingSheet(
  BuildContext context, {
  required PlaybackCoordinator coordinator,
  required LibraryController libraryController,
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
    builder: (_) => FractionallySizedBox(
      heightFactor: 0.88,
      child: NowPlayingSheet(
        coordinator: coordinator,
        libraryController: libraryController,
        initialTab: initialTab,
      ),
    ),
  );
}

class NowPlayingSheet extends StatefulWidget {
  const NowPlayingSheet({
    super.key,
    required this.coordinator,
    required this.libraryController,
    this.initialTab = 0,
  });

  final PlaybackCoordinator coordinator;
  final LibraryController libraryController;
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
                  SegmentedButton<int>(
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
                  const Spacer(),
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
                    onPressed: () =>
                        widget.libraryController.toggleFavorite(track.id),
                    tooltip: isFav ? '取消收藏' : '收藏',
                    icon: Icon(
                      isFav ? Icons.favorite : Icons.favorite_border,
                      color: isFav ? theme.colorScheme.error : null,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              if (playback.errorMessage != null)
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
                    '${track.isCloud ? '115 网盘' : '本地'} · ${track.formatBadge}',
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
                    onPressed: playback.toggleMute,
                    tooltip: playback.muted ? '取消静音' : '静音',
                    icon: Icon(
                      playback.muted || playback.volume == 0
                          ? Icons.volume_off_outlined
                          : Icons.volume_up_outlined,
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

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

    return ListView.builder(
      padding: const EdgeInsets.symmetric(vertical: 16),
      itemCount: lyrics.lines.length,
      itemBuilder: (context, index) {
        final line = lyrics.lines[index];
        final active = lyrics.isSynced && index == playback.activeLyricIndex;
        return InkWell(
          onTap: line.timestamp == null
              ? null
              : () => playback.seek(line.timestamp!),
          borderRadius: BorderRadius.circular(AppTheme.cornerRadius),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
            child: Text(
              line.text,
              textAlign: TextAlign.center,
              style:
                  (active
                          ? theme.textTheme.titleMedium
                          : theme.textTheme.bodyMedium)
                      ?.copyWith(
                        fontWeight: active ? FontWeight.w700 : FontWeight.w400,
                        color: active
                            ? theme.colorScheme.onSurface
                            : theme.colorScheme.onSurfaceVariant,
                      ),
            ),
          ),
        );
      },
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
          child: ListView.builder(
            itemCount: queue.length,
            itemBuilder: (context, index) {
              final track = queue[index];
              final isCurrent = index == playback.queueIndex;
              return ListTile(
                selected: isCurrent,
                leading: TrackArtwork(track: track, size: 40),
                title: Text(
                  track.displayTitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                subtitle: Text(
                  track.displayArtist,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                trailing: IconButton(
                  tooltip: '移出队列',
                  onPressed: () => playback.removeFromQueue(index),
                  icon: const Icon(Icons.close, size: 18),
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
          icon: const Icon(Icons.skip_previous_rounded),
        ),
        IconButton(
          onPressed: playback.togglePlayPause,
          icon: Icon(
            playback.isPlaying ? Icons.pause_rounded : Icons.play_arrow_rounded,
          ),
        ),
        IconButton(
          onPressed: playback.canGoNext ? playback.next : null,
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
      PlaybackMode.shuffle => Icons.shuffle_rounded,
    };
  }
}
