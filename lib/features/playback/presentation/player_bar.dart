import 'package:flutter/material.dart';

import '../../../shared/widgets/track_artwork.dart';
import '../../../shared/widgets/track_list_tile.dart';
import '../../library/presentation/library_controller.dart';
import 'now_playing_sheet.dart';
import 'playback_coordinator.dart';
import 'playback_audio_action.dart';

class PlayerBar extends StatefulWidget {
  const PlayerBar({
    super.key,
    required this.compact,
    required this.coordinator,
    required this.libraryController,
    this.onManageSources,
  });

  final bool compact;
  final PlaybackCoordinator coordinator;
  final LibraryController libraryController;
  final VoidCallback? onManageSources;

  @override
  State<PlayerBar> createState() => _PlayerBarState();
}

class _PlayerBarState extends State<PlayerBar> {
  double? _draggingSeconds;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return AnimatedBuilder(
      animation: widget.coordinator,
      builder: (context, _) {
        final playback = widget.coordinator;
        final track = playback.currentTrack;
        final hasTrack = track != null;
        final totalMs = playback.duration.inMilliseconds;
        final currentMs = _draggingSeconds != null
            ? (_draggingSeconds! * 1000).round()
            : playback.position.inMilliseconds.clamp(
                0,
                totalMs > 0 ? totalMs : 0,
              );
        final progress = totalMs > 0
            ? (currentMs / totalMs).clamp(0.0, 1.0)
            : 0.0;

        return Material(
          color: theme.colorScheme.surface,
          child: SafeArea(
            top: false,
            bottom: !widget.compact,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (hasTrack)
                  SizedBox(
                    height: 12,
                    child: SliderTheme(
                      data: SliderTheme.of(context).copyWith(
                        trackHeight: 2.5,
                        thumbShape: const RoundSliderThumbShape(
                          enabledThumbRadius: 5,
                        ),
                        overlayShape: const RoundSliderOverlayShape(
                          overlayRadius: 10,
                        ),
                      ),
                      child: Slider(
                        value: totalMs > 0
                            ? (currentMs / 1000.0).clamp(0.0, totalMs / 1000.0)
                            : 0.0,
                        max: totalMs > 0 ? totalMs / 1000.0 : 1.0,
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
                    ),
                  )
                else
                  LinearProgressIndicator(
                    value: progress,
                    minHeight: 1.5,
                    backgroundColor: theme.colorScheme.outlineVariant
                        .withValues(alpha: 0.35),
                  ),
                Padding(
                  padding: EdgeInsets.symmetric(
                    horizontal: widget.compact ? 16 : 24,
                    vertical: widget.compact ? 10 : 12,
                  ),
                  child: Row(
                    children: [
                      Expanded(
                        child: InkWell(
                          onTap: hasTrack
                              ? () => showNowPlayingSheet(
                                  context,
                                  coordinator: playback,
                                  libraryController: widget.libraryController,
                                  onManageSources: widget.onManageSources,
                                )
                              : null,
                          borderRadius: BorderRadius.circular(10),
                          child: Row(
                            children: [
                              TrackArtwork(track: track, size: 44),
                              const SizedBox(width: 12),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Text(
                                      track?.displayTitle ?? '尚未播放音乐',
                                      style: theme.textTheme.bodyMedium
                                          ?.copyWith(
                                            fontWeight: hasTrack
                                                ? FontWeight.w600
                                                : FontWeight.w400,
                                          ),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                    const SizedBox(height: 3),
                                    Text(
                                      playback.errorMessage ??
                                          (track?.displayArtist ??
                                              '从音乐库选择一首歌曲'),
                                      style: theme.textTheme.bodySmall
                                          ?.copyWith(
                                            color: playback.errorMessage != null
                                                ? theme.colorScheme.error
                                                : theme
                                                      .colorScheme
                                                      .onSurfaceVariant,
                                          ),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ],
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                      if (!widget.compact) ...[
                        IconButton(
                          onPressed: hasTrack
                              ? playback.cyclePlaybackMode
                              : null,
                          tooltip: playback.mode.label,
                          icon: Icon(_modeIcon(playback.mode), size: 20),
                        ),
                        IconButton(
                          onPressed: hasTrack && playback.canGoPrevious
                              ? playback.previous
                              : null,
                          tooltip: '上一首',
                          icon: const Icon(Icons.skip_previous_rounded),
                        ),
                      ],
                      IconButton(
                        key: const ValueKey('player-play-pause'),
                        onPressed: hasTrack ? playback.togglePlayPause : null,
                        tooltip: !hasTrack
                            ? '选择歌曲后播放'
                            : (playback.isPlaying ? '暂停' : '播放'),
                        icon: playback.isLoading
                            ? const SizedBox(
                                width: 22,
                                height: 22,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : Icon(
                                playback.isPlaying
                                    ? Icons.pause_rounded
                                    : Icons.play_arrow_rounded,
                                size: 32,
                              ),
                      ),
                      IconButton(
                        onPressed: hasTrack && playback.canGoNext
                            ? playback.next
                            : null,
                        tooltip: '下一首',
                        icon: const Icon(Icons.skip_next_rounded),
                      ),
                      if (!widget.compact) ...[
                        const SizedBox(width: 16),
                        Text(
                          '${formatDuration(Duration(milliseconds: currentMs))} / ${formatDuration(playback.duration)}',
                          style: theme.textTheme.bodySmall,
                        ),
                        const SizedBox(width: 12),
                        IconButton(
                          onPressed: hasTrack
                              ? () => showNowPlayingSheet(
                                  context,
                                  coordinator: playback,
                                  libraryController: widget.libraryController,
                                  onManageSources: widget.onManageSources,
                                  initialTab: 1,
                                )
                              : null,
                          tooltip: '歌词',
                          icon: const Icon(Icons.lyrics_outlined, size: 20),
                        ),
                        IconButton(
                          onPressed: playback.queue.isNotEmpty
                              ? () => showNowPlayingSheet(
                                  context,
                                  coordinator: playback,
                                  libraryController: widget.libraryController,
                                  onManageSources: widget.onManageSources,
                                  initialTab: 2,
                                )
                              : null,
                          tooltip: '播放队列',
                          icon: const Icon(
                            Icons.queue_music_outlined,
                            size: 20,
                          ),
                        ),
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
                            size: 20,
                          ),
                        ),
                        SizedBox(
                          width: 96,
                          child: Slider(
                            value: playback.muted ? 0.0 : playback.volume,
                            onChanged: (value) => runPlaybackAudioAction(
                              context,
                              playback,
                              () => playback.setVolume(value),
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ],
            ),
          ),
        );
      },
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
