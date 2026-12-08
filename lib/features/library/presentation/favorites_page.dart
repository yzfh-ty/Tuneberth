import 'package:flutter/material.dart';

import '../../../shared/widgets/empty_state.dart';
import '../../../shared/widgets/track_list_tile.dart';
import '../../offline/domain/offline_downloads.dart';
import '../../offline/presentation/offline_download_action.dart';
import '../../playback/presentation/playback_coordinator.dart';
import '../data/local_audio_file_import.dart';
import '../domain/track_search.dart';
import 'imported_audio_removal_dialog.dart';
import 'library_controller.dart';
import 'track_metadata_editor.dart';
import 'playlist_dialogs.dart';
import 'track_batch_bar.dart';

class FavoritesPage extends StatefulWidget {
  const FavoritesPage({
    super.key,
    required this.libraryController,
    required this.playbackCoordinator,
    required this.onBrowseLibrary,
    required this.compact,
    this.downloads,
  });

  final LibraryController libraryController;
  final PlaybackCoordinator playbackCoordinator;
  final VoidCallback onBrowseLibrary;
  final bool compact;
  final OfflineDownloads? downloads;

  @override
  State<FavoritesPage> createState() => _FavoritesPageState();
}

class _FavoritesPageState extends State<FavoritesPage> {
  final _search = TextEditingController();
  final _selection = TrackSelection();
  final _searchResults = TrackSearchCache();
  bool _busy = false;

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: Listenable.merge([
        widget.libraryController,
        widget.playbackCoordinator,
        widget.downloads,
      ]),
      builder: (context, _) {
        final allTracks = widget.libraryController.favoriteTracks;
        final tracks = _searchResults.filter(allTracks, _search.text);
        _selection.reconcile(tracks);
        if (allTracks.isEmpty) {
          _selection.clear();
          // Background scans can remove the batch bar before its future ends.
          _busy = false;
          return EmptyState(
            icon: Icons.favorite_border,
            title: '还没有收藏的歌曲',
            message: '收藏喜欢的音乐，它们会出现在这里。',
            actionLabel: '查看音乐库',
            onAction: widget.onBrowseLibrary,
          );
        }

        final horizontal = widget.compact ? 16.0 : 28.0;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: EdgeInsets.fromLTRB(horizontal, 0, horizontal, 12),
              child: _selection.active
                  ? TrackBatchBar(
                      tracks: _selection.selected(tracks),
                      visibleCount: tracks.length,
                      library: widget.libraryController,
                      playback: widget.playbackCoordinator,
                      downloads: widget.downloads,
                      onSelectAll: () =>
                          setState(() => _selection.selectAll(tracks)),
                      onClose: () => setState(_selection.clear),
                      onCompleted: () => setState(_selection.clear),
                      onBusyChanged: (busy) {
                        if (mounted) setState(() => _busy = busy);
                      },
                    )
                  : Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        FilledButton.icon(
                          onPressed: tracks.isEmpty
                              ? null
                              : () => widget.playbackCoordinator.playQueue(
                                  tracks,
                                ),
                          icon: const Icon(Icons.play_arrow_rounded),
                          label: Text(
                            _search.text.trim().isEmpty
                                ? '播放全部收藏 (${tracks.length})'
                                : '播放搜索结果 (${tracks.length})',
                          ),
                        ),
                        OutlinedButton.icon(
                          onPressed: tracks.isEmpty
                              ? null
                              : () => setState(() => _selection.active = true),
                          icon: const Icon(Icons.checklist),
                          label: const Text('选择歌曲'),
                        ),
                      ],
                    ),
            ),
            Padding(
              padding: EdgeInsets.fromLTRB(horizontal, 0, horizontal, 12),
              child: TextField(
                key: const ValueKey('favorites-search'),
                controller: _search,
                enabled: !_busy,
                decoration: InputDecoration(
                  hintText: '搜索收藏中的歌曲、艺术家或专辑',
                  prefixIcon: const Icon(Icons.search),
                  suffixIcon: _search.text.isEmpty
                      ? null
                      : IconButton(
                          tooltip: '清空收藏搜索',
                          onPressed: () => setState(() {
                            _search.clear();
                            _selection.clearIds();
                          }),
                          icon: const Icon(Icons.clear),
                        ),
                ),
                onChanged: (_) => setState(_selection.clearIds),
              ),
            ),
            Expanded(
              child: tracks.isEmpty
                  ? EmptyState(
                      icon: Icons.search_off,
                      title: '收藏中没有匹配的歌曲',
                      message: '换个关键词试试。',
                      actionLabel: '清空搜索',
                      onAction: () => setState(() => _search.clear()),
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
                            widget.playbackCoordinator.currentTrack?.id ==
                            track.id;
                        return TrackListTile(
                          track: track,
                          onEditMetadata: () => showTrackMetadataEditor(
                            context,
                            library: widget.libraryController,
                            track: track,
                          ),
                          editMetadataEnabled: widget.libraryController
                              .canEditMetadata(track),
                          isCurrent: isCurrent,
                          isPlaying:
                              isCurrent && widget.playbackCoordinator.isPlaying,
                          selected: _selection.active
                              ? _selection.ids.contains(track.id)
                              : null,
                          onSelect: _busy
                              ? null
                              : () =>
                                    setState(() => _selection.toggle(track.id)),
                          isFavorite: true,
                          onTap: () => widget.playbackCoordinator.playQueue(
                            tracks,
                            startIndex: index,
                          ),
                          onToggleFavorite: () =>
                              widget.libraryController.toggleFavorite(track.id),
                          onAddToQueue: () =>
                              widget.playbackCoordinator.addToQueue(track),
                          onPlayNext: () =>
                              widget.playbackCoordinator.playNext(track),
                          onRemoveFromLibrary:
                              LocalAudioFileImport.isStandalone(track)
                              ? () => showRemoveImportedAudioDialog(
                                  context,
                                  library: widget.libraryController,
                                  playback: widget.playbackCoordinator,
                                  tracks: [track],
                                )
                              : null,
                          downloadLabel: offlineDownloadLabel(
                            widget.downloads,
                            track,
                          ),
                          onDownload: offlineDownloadCallback(
                            context,
                            widget.downloads,
                            track,
                          ),
                          onAddToPlaylist: () => showAddToPlaylistDialog(
                            context,
                            libraryController: widget.libraryController,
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
