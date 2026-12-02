import 'package:flutter/material.dart';

import '../../../shared/widgets/empty_state.dart';
import '../../../shared/widgets/track_list_tile.dart';
import '../../playback/presentation/playback_coordinator.dart';
import 'library_controller.dart';
import 'playlist_dialogs.dart';

class FavoritesPage extends StatelessWidget {
  const FavoritesPage({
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
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: Listenable.merge([libraryController, playbackCoordinator]),
      builder: (context, _) {
        final tracks = libraryController.favoriteTracks;
        if (tracks.isEmpty) {
          return EmptyState(
            icon: Icons.favorite_border,
            title: '还没有收藏的歌曲',
            message: '收藏喜欢的音乐，它们会出现在这里。',
            actionLabel: '查看音乐库',
            onAction: onBrowseLibrary,
          );
        }

        final horizontal = compact ? 16.0 : 28.0;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: EdgeInsets.fromLTRB(horizontal, 0, horizontal, 12),
              child: Row(
                children: [
                  FilledButton.icon(
                    onPressed: () => playbackCoordinator.playQueue(tracks),
                    icon: const Icon(Icons.play_arrow_rounded),
                    label: Text('播放全部收藏 (${tracks.length})'),
                  ),
                ],
              ),
            ),
            Expanded(
              child: ListView.builder(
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
                      playbackCoordinator.currentTrack?.id == track.id;
                  return TrackListTile(
                    track: track,
                    isCurrent: isCurrent,
                    isPlaying: isCurrent && playbackCoordinator.isPlaying,
                    isFavorite: true,
                    onTap: () => playbackCoordinator.playQueue(
                      tracks,
                      startIndex: index,
                    ),
                    onToggleFavorite: () =>
                        libraryController.toggleFavorite(track.id),
                    onAddToQueue: () => playbackCoordinator.addToQueue(track),
                    onAddToPlaylist: () => showAddToPlaylistDialog(
                      context,
                      libraryController: libraryController,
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
}
