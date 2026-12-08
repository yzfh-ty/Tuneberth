import 'package:flutter/material.dart';

import '../../app/app_theme.dart';
import '../../features/library/domain/music_track.dart';
import 'track_artwork.dart';

String formatDuration(Duration? duration) {
  if (duration == null || duration < Duration.zero) return '--:--';
  final totalSeconds = duration.inSeconds;
  final minutes = totalSeconds ~/ 60;
  final seconds = totalSeconds % 60;
  return '${minutes.toString().padLeft(2, '0')}:${seconds.toString().padLeft(2, '0')}';
}

class TrackListTile extends StatelessWidget {
  const TrackListTile({
    super.key,
    required this.track,
    required this.isPlaying,
    required this.isCurrent,
    required this.isFavorite,
    required this.onTap,
    required this.onToggleFavorite,
    required this.onAddToQueue,
    required this.onAddToPlaylist,
    this.onRemoveFromPlaylist,
    this.onRemoveFromLibrary,
    this.onPlayNext,
    this.onDownload,
    this.downloadLabel,
    this.onRemoveDownload,
    this.onEditMetadata,
    this.editMetadataEnabled = true,
    this.selected,
    this.onSelect,
  });

  final MusicTrack track;
  final bool isPlaying;
  final bool isCurrent;
  final bool isFavorite;
  final VoidCallback onTap;
  final VoidCallback onToggleFavorite;
  final VoidCallback onAddToQueue;
  final VoidCallback onAddToPlaylist;
  final VoidCallback? onRemoveFromPlaylist;
  final VoidCallback? onRemoveFromLibrary;
  final VoidCallback? onPlayNext;
  final VoidCallback? onDownload;
  final String? downloadLabel;
  final VoidCallback? onRemoveDownload;
  final VoidCallback? onEditMetadata;
  final bool editMetadataEnabled;

  /// Non-null shows a checkbox and uses row taps to change selection.
  final bool? selected;
  final VoidCallback? onSelect;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final subtitleParts = <String>[
      track.displayArtist,
      if (track.album.trim().isNotEmpty) track.album.trim(),
    ];

    return Material(
      color: selected == true || isCurrent
          ? theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.7)
          : Colors.transparent,
      borderRadius: BorderRadius.circular(AppTheme.cornerRadius),
      child: InkWell(
        onTap: selected == null ? onTap : onSelect,
        onLongPress: onSelect,
        borderRadius: BorderRadius.circular(AppTheme.cornerRadius),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          child: Row(
            children: [
              if (selected != null)
                Checkbox(
                  value: selected,
                  onChanged: onSelect == null ? null : (_) => onSelect!(),
                  semanticLabel: '选择 ${track.displayTitle}',
                )
              else
                Stack(
                  alignment: Alignment.center,
                  children: [
                    TrackArtwork(track: track, size: 44),
                    if (isCurrent)
                      Container(
                        width: 44,
                        height: 44,
                        decoration: BoxDecoration(
                          color: Colors.black.withValues(alpha: 0.45),
                          borderRadius: BorderRadius.circular(
                            AppTheme.cornerRadius,
                          ),
                        ),
                        child: Icon(
                          isPlaying
                              ? Icons.graphic_eq_rounded
                              : Icons.play_arrow_rounded,
                          color: Colors.white,
                          size: 22,
                        ),
                      ),
                  ],
                ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      track.displayTitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodyMedium?.copyWith(
                        fontWeight: isCurrent
                            ? FontWeight.w700
                            : FontWeight.w500,
                      ),
                    ),
                    const SizedBox(height: 3),
                    Row(
                      children: [
                        _SourceChip(
                          label: track.needsRelink
                              ? '待重新关联'
                              : track.isOffline
                              ? '离线'
                              : track.isCloud
                              ? '115'
                              : '本地',
                          accent: track.isLossless,
                        ),
                        if (track.extension.isNotEmpty) ...[
                          const SizedBox(width: 6),
                          _SourceChip(
                            label: track.extension.toUpperCase(),
                            accent: track.isLossless,
                          ),
                        ],
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            subtitleParts.join(' · '),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: theme.colorScheme.onSurfaceVariant,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Text(
                formatDuration(track.duration),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
              if (selected == null)
                IconButton(
                  onPressed: onToggleFavorite,
                  tooltip: isFavorite ? '取消收藏' : '收藏',
                  icon: Icon(
                    isFavorite ? Icons.favorite : Icons.favorite_border,
                    size: 20,
                    color: isFavorite
                        ? theme.colorScheme.error
                        : theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              if (selected == null)
                PopupMenuButton<String>(
                  tooltip: '更多操作',
                  icon: Icon(
                    Icons.more_horiz,
                    size: 20,
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                  onSelected: (value) {
                    switch (value) {
                      case 'next':
                        onPlayNext?.call();
                      case 'queue':
                        onAddToQueue();
                      case 'playlist':
                        onAddToPlaylist();
                      case 'remove':
                        onRemoveFromPlaylist?.call();
                      case 'download':
                        onDownload?.call();
                      case 'removeDownload':
                        onRemoveDownload?.call();
                      case 'removeLibrary':
                        onRemoveFromLibrary?.call();
                      case 'editMetadata':
                        if (editMetadataEnabled) onEditMetadata?.call();
                    }
                  },
                  itemBuilder: (_) => [
                    if (onEditMetadata != null)
                      PopupMenuItem(
                        value: 'editMetadata',
                        enabled: editMetadataEnabled,
                        child: const Text('编辑歌曲信息'),
                      ),
                    if (onPlayNext != null)
                      const PopupMenuItem(value: 'next', child: Text('下一首播放')),
                    const PopupMenuItem(value: 'queue', child: Text('添加到播放队列')),
                    const PopupMenuItem(
                      value: 'playlist',
                      child: Text('添加到歌单'),
                    ),
                    if (downloadLabel != null && !track.needsRelink)
                      PopupMenuItem(
                        value: 'download',
                        enabled: onDownload != null,
                        child: Text(downloadLabel!),
                      ),
                    if (onRemoveFromPlaylist != null)
                      const PopupMenuItem(
                        value: 'remove',
                        child: Text('从歌单移除'),
                      ),
                    if (onRemoveDownload != null)
                      const PopupMenuItem(
                        value: 'removeDownload',
                        child: Text('删除离线副本'),
                      ),
                    if (onRemoveFromLibrary != null)
                      const PopupMenuItem(
                        value: 'removeLibrary',
                        child: Text('从曲库移除'),
                      ),
                  ],
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _SourceChip extends StatelessWidget {
  const _SourceChip({required this.label, this.accent = false});

  final String label;
  final bool accent;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(4),
        border: Border.all(
          color: accent
              ? theme.colorScheme.onSurface.withValues(alpha: 0.35)
              : theme.colorScheme.outlineVariant,
          width: 0.7,
        ),
      ),
      child: Text(
        label,
        style: theme.textTheme.labelSmall?.copyWith(
          fontSize: 10,
          color: theme.colorScheme.onSurfaceVariant,
          fontWeight: accent ? FontWeight.w600 : FontWeight.w500,
        ),
      ),
    );
  }
}
