import 'package:flutter/material.dart';

import '../../../shared/widgets/track_artwork.dart';
import '../../../shared/widgets/track_list_tile.dart';
import '../../library/domain/music_playlist.dart';
import '../../library/domain/music_track.dart';
import 'playback_coordinator.dart';

Future<void> showPlaybackHistory(
  BuildContext context,
  PlaybackCoordinator playback,
) => showModalBottomSheet<void>(
  context: context,
  useSafeArea: true,
  isScrollControlled: true,
  backgroundColor: Theme.of(context).colorScheme.surface,
  builder: (_) => _PlaybackHistorySheet(playback: playback),
);

typedef _HistoryItem = ({MusicTrack track, PlayHistoryEntry entry});

class _PlaybackHistorySheet extends StatefulWidget {
  const _PlaybackHistorySheet({required this.playback});

  final PlaybackCoordinator playback;

  @override
  State<_PlaybackHistorySheet> createState() => _PlaybackHistorySheetState();
}

class _PlaybackHistorySheetState extends State<_PlaybackHistorySheet> {
  List<_HistoryItem>? _items;
  bool _loading = true;
  bool _busy = false;
  bool _confirming = false;
  String? _error;
  VoidCallback? _retry;

  bool get _canManage =>
      !_loading && !_busy && !_confirming && (_items?.isNotEmpty ?? false);

  @override
  void initState() {
    super.initState();
    _reload();
  }

  Future<void> _reload() async {
    setState(() {
      _loading = true;
      _error = null;
      _retry = null;
    });
    try {
      final items = await widget.playback.recentHistory();
      if (mounted) setState(() => _items = items);
    } catch (_) {
      if (mounted) {
        setState(() {
          _items = null;
          _error = '读取播放历史失败，请重试。';
          _retry = _reload;
        });
      }
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _confirmRemoval([_HistoryItem? item]) async {
    if (!_canManage) return;
    setState(() => _confirming = true);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        key: const ValueKey('history-confirm-dialog'),
        backgroundColor: Theme.of(dialogContext).colorScheme.surface,
        scrollable: true,
        title: Text(item == null ? '清空全部播放记录？' : '删除播放记录？'),
        content: Text(
          '${item == null ? '将清空全部播放记录。' : '将删除“${item.track.displayTitle}”的播放记录。'}'
          '此操作不影响当前播放、曲库、收藏或播放队列。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const ValueKey('confirm-history-remove'),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(item == null ? '清空全部' : '删除'),
          ),
        ],
      ),
    );
    if (!mounted) return;
    setState(() => _confirming = false);
    if (confirmed == true) await _remove(item);
  }

  Future<void> _remove(_HistoryItem? item) async {
    if (_busy || !mounted) return;
    setState(() {
      _busy = true;
      _error = null;
      _retry = null;
    });
    var committed = false;
    try {
      if (item == null) {
        await widget.playback.clearHistory();
      } else {
        await widget.playback.removeHistory(item.track.id);
      }
      committed = true;
      // Re-read SQLite through the coordinator before reporting success. Do
      // not infer a global clear from the at-most-100 visible history rows.
      final items = await widget.playback.recentHistory();
      if (!mounted) return;
      setState(() => _items = items);
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(content: Text(item == null ? '已清空全部播放记录。' : '已删除播放记录。')),
        );
    } catch (_) {
      if (mounted) {
        setState(() {
          if (committed) {
            _items = null;
            _error = '播放记录已更新，但读取失败，请重试。';
            _retry = _reload;
          } else {
            _error = item == null ? '未能清空播放记录，请重试。' : '未能删除播放记录，请重试。';
            _retry = () => _confirmRemoval(item);
          }
        });
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Widget _errorMessage() => Padding(
    padding: const EdgeInsets.all(16),
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Flexible(child: Text(_error!)),
        const SizedBox(width: 8),
        TextButton(
          key: const ValueKey('history-retry'),
          onPressed: _busy || _loading || _confirming ? null : _retry,
          child: const Text('重试'),
        ),
      ],
    ),
  );

  @override
  Widget build(BuildContext context) => FractionallySizedBox(
    key: const ValueKey('playback-history-sheet'),
    heightFactor: .8,
    child: Column(
      children: [
        ListTile(
          title: const Text('最近播放'),
          trailing: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextButton(
                key: const ValueKey('history-clear-button'),
                onPressed: _canManage ? _confirmRemoval : null,
                child: const Text('清空'),
              ),
              IconButton(
                tooltip: '关闭',
                onPressed: () => Navigator.pop(context),
                icon: const Icon(Icons.close),
              ),
            ],
          ),
        ),
        const Divider(height: 1),
        if (_busy) const LinearProgressIndicator(minHeight: 2),
        if (_error != null && _items != null) _errorMessage(),
        Expanded(child: _buildHistory()),
      ],
    ),
  );

  Widget _buildHistory() {
    if (_loading) return const Center(child: CircularProgressIndicator());
    final items = _items;
    if (items == null) return Center(child: _errorMessage());
    if (items.isEmpty) return const Center(child: Text('还没有播放记录'));
    return ListView.builder(
      itemCount: items.length,
      itemBuilder: (context, index) {
        final item = items[index];
        final date = MaterialLocalizations.of(context)
            .formatShortDate(item.entry.lastPlayedAt.toLocal());
        return ListTile(
          key: ValueKey('history-track-${item.track.id}'),
          leading: TrackArtwork(track: item.track, size: 44),
          title: Text(
            item.track.displayTitle,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          subtitle: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '${item.track.displayArtist} · $date',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              Text(
                '上次听到 ${formatDuration(Duration(milliseconds: item.entry.lastPositionMs))} · 播放 ${item.entry.playCount} 次',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ],
          ),
          isThreeLine: true,
          trailing: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.play_arrow_rounded),
              PopupMenuButton<String>(
                key: ValueKey('history-menu-${item.track.id}'),
                tooltip: '播放记录操作',
                enabled: _canManage,
                icon: const Icon(Icons.more_horiz),
                onSelected: (_) => _confirmRemoval(item),
                itemBuilder: (_) => [
                  const PopupMenuItem(
                    key: ValueKey('history-delete-menu-item'),
                    value: 'delete',
                    child: Text('删除播放记录'),
                  ),
                ],
              ),
            ],
          ),
          onTap: () {
            widget.playback.playQueue(
              items.map((item) => item.track).toList(),
              startIndex: index,
              resumeLastPosition: true,
            );
            Navigator.pop(context);
          },
        );
      },
    );
  }
}
