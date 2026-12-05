import 'dart:collection';

import 'package:flutter/material.dart';

import '../../offline/domain/offline_downloads.dart';
import '../../playback/presentation/playback_coordinator.dart';
import '../data/local_audio_file_import.dart';
import '../domain/music_track.dart';
import 'imported_audio_removal_dialog.dart';
import 'library_controller.dart';
import 'playlist_dialogs.dart';

/// Selection belongs to the visible result set; hidden identities are pruned.
final class TrackSelection {
  bool active = false;
  final _ids = <String>{};
  late final Set<String> ids = UnmodifiableSetView(_ids);
  Iterable<MusicTrack>? _visible;
  int _revision = 0;
  int _cachedRevision = -1;
  List<MusicTrack> _cachedTracks = const [];

  void toggle(String id) {
    active = true;
    if (!_ids.add(id)) _ids.remove(id);
    _revision++;
  }

  void selectAll(Iterable<MusicTrack> visible) {
    active = true;
    _ids
      ..clear()
      ..addAll(visible.map((track) => track.id));
    _revision++;
  }

  void reconcile(Iterable<MusicTrack> visible) {
    if (identical(visible, _visible)) return;
    _visible = visible;
    if (_ids.isNotEmpty) _ids.retainAll(visible.map((track) => track.id));
    _revision++;
  }

  List<MusicTrack> selected(Iterable<MusicTrack> visible) {
    reconcile(visible);
    if (_cachedRevision == _revision) return _cachedTracks;
    _cachedTracks = _ids.isEmpty
        ? const []
        : List.unmodifiable([
            for (final track in visible)
              if (_ids.contains(track.id)) track,
          ]);
    _cachedRevision = _revision;
    return _cachedTracks;
  }

  void clearIds() {
    if (_ids.isEmpty) return;
    _ids.clear();
    _revision++;
  }

  void clear() {
    active = false;
    clearIds();
  }
}

/// The same batch operations are used by library, favorites and playlist rows.
class TrackBatchBar extends StatefulWidget {
  const TrackBatchBar({
    super.key,
    required this.tracks,
    required this.visibleCount,
    required this.library,
    required this.playback,
    required this.onSelectAll,
    required this.onClose,
    required this.onCompleted,
    this.onBusyChanged,
    this.downloads,
    this.removeFromPlaylistId,
  });

  final List<MusicTrack> tracks;
  final int visibleCount;
  final LibraryController library;
  final PlaybackCoordinator playback;
  final OfflineDownloads? downloads;
  final int? removeFromPlaylistId;
  final VoidCallback onSelectAll;
  final VoidCallback onClose;
  final VoidCallback onCompleted;
  final ValueChanged<bool>? onBusyChanged;

  @override
  State<TrackBatchBar> createState() => _TrackBatchBarState();
}

class _TrackBatchBarState extends State<TrackBatchBar> {
  bool _busy = false;
  bool _choosingDialog = false;
  LibraryController? _favoriteLibrary;
  List<MusicTrack>? _favoriteSelection;
  int _favoriteRevision = -1;
  bool _allFavorite = false;

  @override
  Widget build(BuildContext context) {
    if (!identical(_favoriteLibrary, widget.library) ||
        !identical(_favoriteSelection, widget.tracks) ||
        _favoriteRevision != widget.library.favoritesRevision) {
      _favoriteLibrary = widget.library;
      _favoriteSelection = widget.tracks;
      _favoriteRevision = widget.library.favoritesRevision;
      _allFavorite =
          widget.tracks.isNotEmpty &&
          widget.tracks.every((track) => widget.library.isFavorite(track.id));
    }
    return Wrap(
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: 4,
      runSpacing: 4,
      children: [
        IconButton(
          tooltip: '退出选择',
          onPressed: _busy ? null : widget.onClose,
          icon: const Icon(Icons.close),
        ),
        Text('已选 ${widget.tracks.length} 首'),
        TextButton(
          onPressed: _busy || widget.visibleCount == 0
              ? null
              : widget.onSelectAll,
          child: const Text('全选当前结果'),
        ),
        if (_busy && !_choosingDialog)
          const Padding(
            padding: EdgeInsets.all(12),
            child: SizedBox.square(
              dimension: 20,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
          ),
        PopupMenuButton<String>(
          tooltip: '批量操作',
          enabled: !_busy && widget.tracks.isNotEmpty,
          onSelected: _perform,
          itemBuilder: (_) => [
            const PopupMenuItem(value: 'queue', child: Text('添加到播放队列')),
            PopupMenuItem(
              value: _allFavorite ? 'unfavorite' : 'favorite',
              child: Text(_allFavorite ? '取消收藏所选' : '收藏所选'),
            ),
            const PopupMenuItem(value: 'playlist', child: Text('添加到歌单')),
            if (widget.downloads != null &&
                widget.tracks.any((track) => track.isCloud))
              PopupMenuItem(
                value: 'download',
                enabled:
                    widget.downloads?.connectionState ==
                    OfflineConnectionState.ready,
                child: const Text('下载所选云端歌曲'),
              ),
            if (widget.removeFromPlaylistId != null)
              const PopupMenuItem(value: 'remove', child: Text('从此歌单移除所选')),
            if (widget.tracks.every(LocalAudioFileImport.isStandalone))
              const PopupMenuItem(
                value: 'removeLibrary',
                child: Text('从曲库移除所选'),
              ),
          ],
          child: const Padding(
            padding: EdgeInsets.symmetric(horizontal: 12, vertical: 12),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text('批量操作'),
                SizedBox(width: 4),
                Icon(Icons.expand_more),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Future<void> _perform(String operation) async {
    if (_busy || widget.tracks.isEmpty) return;
    final tracks = List<MusicTrack>.of(widget.tracks);
    final library = widget.library;
    final playback = widget.playback;
    final downloads = widget.downloads;
    final playlistId = widget.removeFromPlaylistId;
    setState(() {
      _busy = true;
      _choosingDialog = operation == 'playlist' || operation == 'removeLibrary';
    });
    widget.onBusyChanged?.call(true);
    var completed = true;
    String? message;
    try {
      switch (operation) {
        case 'queue':
          playback.addTracksToQueue(tracks);
          message = '已将所选歌曲加入播放队列。';
        case 'favorite':
        case 'unfavorite':
          await library.setFavorites(
            tracks.map((track) => track.id),
            operation == 'favorite',
          );
          message = operation == 'favorite' ? '已收藏所选歌曲。' : '已取消所选歌曲的收藏。';
        case 'playlist':
          completed = await showAddTracksToPlaylistDialog(
            context,
            libraryController: library,
            tracks: tracks,
          );
        case 'remove':
          if (playlistId == null) return;
          await library.removeTracksFromPlaylist(
            playlistId,
            tracks.map((track) => track.id),
          );
          message = '已从此歌单移除所选歌曲。';
        case 'removeLibrary':
          completed = await showRemoveImportedAudioDialog(
            context,
            library: library,
            playback: playback,
            tracks: tracks,
            onConfirmed: () {
              if (mounted) setState(() => _choosingDialog = false);
            },
          );
        case 'download':
          if (downloads == null) return;
          if (downloads.connectionState != OfflineConnectionState.ready) {
            throw const OfflineDownloadsUnavailableException();
          }
          final result = await downloads.enqueueBatch(tracks);
          completed = result.failed == 0;
          message =
              '已加入 ${result.accepted} 首，跳过 ${result.skipped} 首${result.failed > 0 ? '，失败 ${result.failed} 首，请检查账号和存储后重试' : ''}。';
      }
      if (!mounted) return;
      if (message != null) _showMessage(message);
      if (completed) widget.onCompleted();
    } catch (_) {
      if (mounted) _showMessage('批量操作失败，已保留选择，请刷新曲库后重试。');
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _choosingDialog = false;
        });
        widget.onBusyChanged?.call(false);
      }
    }
  }

  void _showMessage(String message) =>
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(message)));
}
