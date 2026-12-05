import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

import 'playback_coordinator.dart';

/// Fixed lyric rows keep long songs lazy while enabling accurate follow mode.
class SyncedLyricsView extends StatefulWidget {
  const SyncedLyricsView({super.key, required this.playback});
  final PlaybackCoordinator playback;

  @override
  State<SyncedLyricsView> createState() => _SyncedLyricsViewState();
}

class _SyncedLyricsViewState extends State<SyncedLyricsView> {
  static const _rowHeight = 76.0;
  final _scroll = ScrollController();
  bool _following = true;
  int? _lastActive;

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  void _follow() {
    if (!_following) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scroll.hasClients || !_following) return;
      final index = widget.playback.activeLyricIndex.clamp(0, 100000);
      final target =
          (index * _rowHeight -
                  _scroll.position.viewportDimension / 2 +
                  _rowHeight / 2)
              .clamp(0.0, _scroll.position.maxScrollExtent);
      _scroll.animateTo(
        target,
        duration: const Duration(milliseconds: 250),
        curve: Curves.easeOut,
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    final playback = widget.playback;
    final lyrics = playback.lyrics;
    final theme = Theme.of(context);
    if (_lastActive != playback.activeLyricIndex) {
      _lastActive = playback.activeLyricIndex;
      _follow();
    }
    return Column(
      children: [
        if (lyrics.isSynced)
          Wrap(
            alignment: WrapAlignment.center,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              IconButton(
                tooltip: '歌词提前 0.5 秒',
                onPressed: () => playback.setLyricOffset(
                  playback.lyricOffset - const Duration(milliseconds: 500),
                ),
                icon: const Icon(Icons.remove),
              ),
              TextButton(
                onPressed: () => playback.setLyricOffset(Duration.zero),
                child: Text(
                  '歌词偏移 ${playback.lyricOffset.inMilliseconds >= 0 ? '+' : ''}${(playback.lyricOffset.inMilliseconds / 1000).toStringAsFixed(1)} 秒',
                ),
              ),
              IconButton(
                tooltip: '歌词延后 0.5 秒',
                onPressed: () => playback.setLyricOffset(
                  playback.lyricOffset + const Duration(milliseconds: 500),
                ),
                icon: const Icon(Icons.add),
              ),
              if (!_following)
                TextButton.icon(
                  onPressed: () {
                    setState(() => _following = true);
                    _follow();
                  },
                  icon: const Icon(Icons.my_location, size: 18),
                  label: const Text('跟随播放'),
                ),
            ],
          ),
        Expanded(
          child: NotificationListener<UserScrollNotification>(
            onNotification: (event) {
              if (event.direction != ScrollDirection.idle && _following) {
                setState(() => _following = false);
              }
              return false;
            },
            child: ListView.builder(
              key: const ValueKey('lyrics-list'),
              controller: _scroll,
              itemExtent: lyrics.isSynced ? _rowHeight : null,
              padding: const EdgeInsets.symmetric(vertical: 16),
              itemCount: lyrics.lines.length,
              itemBuilder: (context, index) {
                final line = lyrics.lines[index];
                final active =
                    lyrics.isSynced && index == playback.activeLyricIndex;
                return Tooltip(
                  message: line.text,
                  child: InkWell(
                    key: ValueKey('lyric-line-$index'),
                    onTap: line.timestamp == null
                        ? null
                        : () => playback.seekLyric(line.timestamp!),
                    borderRadius: BorderRadius.circular(12),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 10,
                      ),
                      child: Center(
                        child: Text(
                          line.text,
                          maxLines: lyrics.isSynced ? 2 : null,
                          overflow: lyrics.isSynced
                              ? TextOverflow.ellipsis
                              : null,
                          textAlign: TextAlign.center,
                          style:
                              (active
                                      ? theme.textTheme.titleMedium
                                      : theme.textTheme.bodyMedium)
                                  ?.copyWith(
                                    fontWeight: active
                                        ? FontWeight.w700
                                        : FontWeight.w400,
                                    color: active
                                        ? theme.colorScheme.onSurface
                                        : theme.colorScheme.onSurfaceVariant,
                                  ),
                        ),
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
        ),
      ],
    );
  }
}
