import 'package:flutter/material.dart';

import '../../../app/app_theme.dart';
import '../../../shared/widgets/empty_state.dart';
import '../../../shared/widgets/track_list_tile.dart';
import '../../playback/presentation/playback_coordinator.dart';
import '../domain/music_playlist.dart';
import 'library_controller.dart';
import 'playlist_dialogs.dart';

class PlaylistsPage extends StatefulWidget {
  const PlaylistsPage({
    super.key,
    required this.libraryController,
    required this.playbackCoordinator,
    required this.onBrowseLibrary,
    required this.compact,
  });

  final LibraryController libraryController;
  final PlaybackCoordinator playbackCoordinator;
  final VoidCallback onBrowseLibrary;
  final bool compact;

  @override
  State<PlaylistsPage> createState() => _PlaylistsPageState();
}

class _PlaylistsPageState extends State<PlaylistsPage> {
  int? _selectedPlaylistId;

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: Listenable.merge([
        widget.libraryController,
        widget.playbackCoordinator,
      ]),
      builder: (context, _) {
        final playlists = widget.libraryController.playlists;
        final horizontal = widget.compact ? 16.0 : 28.0;

        MusicPlaylist? activePlaylist;
        if (_selectedPlaylistId != null) {
          activePlaylist = playlists
              .where((p) => p.id == _selectedPlaylistId)
              .firstOrNull;
          if (activePlaylist == null) {
            _selectedPlaylistId = null;
          }
        }

        if (activePlaylist != null) {
          return _buildPlaylistDetail(
            context,
            activePlaylist,
            horizontal: horizontal,
          );
        }

        if (playlists.isEmpty) {
          return Column(
            children: [
              Padding(
                padding: EdgeInsets.fromLTRB(horizontal, 0, horizontal, 8),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: OutlinedButton.icon(
                    key: const ValueKey('create-playlist-button'),
                    onPressed: () => _createPlaylist(context),
                    icon: const Icon(Icons.add),
                    label: const Text('新建歌单'),
                  ),
                ),
              ),
              Expanded(
                child: EmptyState(
                  icon: Icons.queue_music_outlined,
                  title: '你的歌单会出现在这里',
                  message: '用歌单整理不同场景下想听的音乐。',
                  actionLabel: '查看音乐库',
                  onAction: widget.onBrowseLibrary,
                ),
              ),
            ],
          );
        }

        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: EdgeInsets.fromLTRB(horizontal, 0, horizontal, 12),
              child: FilledButton.icon(
                key: const ValueKey('create-playlist-button'),
                onPressed: () => _createPlaylist(context),
                icon: const Icon(Icons.add),
                label: const Text('新建歌单'),
              ),
            ),
            Expanded(
              child: ListView.separated(
                padding: EdgeInsets.fromLTRB(horizontal, 0, horizontal, 24),
                itemCount: playlists.length,
                separatorBuilder: (_, _) => const SizedBox(height: 8),
                itemBuilder: (context, index) {
                  final playlist = playlists[index];
                  final tracks = widget.libraryController.tracksForPlaylist(
                    playlist,
                  );
                  return Material(
                    color: Theme.of(context).colorScheme.surface,
                    borderRadius: BorderRadius.circular(AppTheme.cornerRadius),
                    child: ListTile(
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(
                          AppTheme.cornerRadius,
                        ),
                      ),
                      leading: Container(
                        width: 44,
                        height: 44,
                        decoration: BoxDecoration(
                          color: Theme.of(context)
                              .colorScheme
                              .surfaceContainerHighest,
                          borderRadius: BorderRadius.circular(
                            AppTheme.cornerRadius,
                          ),
                        ),
                        child: const Icon(Icons.queue_music_outlined),
                      ),
                      title: Text(playlist.name),
                      subtitle: Text('${tracks.length} 首歌曲'),
                      onTap: () =>
                          setState(() => _selectedPlaylistId = playlist.id),
                      trailing: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (tracks.isNotEmpty)
                            IconButton(
                              tooltip: '播放歌单',
                              onPressed: () =>
                                  widget.playbackCoordinator.playQueue(tracks),
                              icon: const Icon(Icons.play_arrow_rounded),
                            ),
                          PopupMenuButton<String>(
                            onSelected: (value) async {
                              if (value == 'rename') {
                                final renamed = await showPlaylistNameDialog(
                                  context,
                                  title: '重命名歌单',
                                  initialValue: playlist.name,
                                  confirmLabel: '保存',
                                );
                                if (renamed != null) {
                                  await widget.libraryController.renamePlaylist(
                                    playlist.id,
                                    renamed,
                                  );
                                }
                              } else if (value == 'delete') {
                                await widget.libraryController.deletePlaylist(
                                  playlist.id,
                                );
                              }
                            },
                            itemBuilder: (_) => const [
                              PopupMenuItem(
                                value: 'rename',
                                child: Text('重命名'),
                              ),
                              PopupMenuItem(
                                value: 'delete',
                                child: Text('删除歌单'),
                              ),
                            ],
                          ),
                        ],
                      ),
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

  Widget _buildPlaylistDetail(
    BuildContext context,
    MusicPlaylist playlist, {
    required double horizontal,
  }) {
    final tracks = widget.libraryController.tracksForPlaylist(playlist);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: EdgeInsets.fromLTRB(horizontal, 0, horizontal, 12),
          child: Row(
            children: [
              IconButton(
                onPressed: () => setState(() => _selectedPlaylistId = null),
                tooltip: '返回歌单列表',
                icon: const Icon(Icons.arrow_back),
              ),
              const SizedBox(width: 4),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      playlist.name,
                      style: Theme.of(context).textTheme.titleLarge
                          ?.copyWith(fontWeight: FontWeight.w700),
                    ),
                    Text(
                      '${tracks.length} 首歌曲',
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: Theme.of(context).colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              if (tracks.isNotEmpty)
                FilledButton.icon(
                  onPressed: () => widget.playbackCoordinator.playQueue(tracks),
                  icon: const Icon(Icons.play_arrow_rounded),
                  label: const Text('播放全部'),
                ),
            ],
          ),
        ),
        Expanded(
          child: tracks.isEmpty
              ? EmptyState(
                  icon: Icons.music_note_outlined,
                  title: '这个歌单还没有歌曲',
                  message: '在音乐库中点击曲目右侧菜单即可添加到此歌单。',
                  actionLabel: '去音乐库添加',
                  onAction: widget.onBrowseLibrary,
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
                    final isCurrent =
                        widget.playbackCoordinator.currentTrack?.id == track.id;
                    return TrackListTile(
                      track: track,
                      isCurrent: isCurrent,
                      isPlaying:
                          isCurrent && widget.playbackCoordinator.isPlaying,
                      isFavorite: widget.libraryController.isFavorite(track.id),
                      onTap: () => widget.playbackCoordinator.playQueue(
                        tracks,
                        startIndex: index,
                      ),
                      onToggleFavorite: () =>
                          widget.libraryController.toggleFavorite(track.id),
                      onAddToQueue: () =>
                          widget.playbackCoordinator.addToQueue(track),
                      onAddToPlaylist: () => showAddToPlaylistDialog(
                        context,
                        libraryController: widget.libraryController,
                        track: track,
                      ),
                      onRemoveFromPlaylist: () => widget.libraryController
                          .removeTrackFromPlaylist(playlist.id, track.id),
                    );
                  },
                ),
        ),
      ],
    );
  }

  Future<void> _createPlaylist(BuildContext context) async {
    final name = await showPlaylistNameDialog(
      context,
      title: '新建歌单',
      confirmLabel: '创建',
    );
    if (name != null) {
      await widget.libraryController.createPlaylist(name);
    }
  }
}
