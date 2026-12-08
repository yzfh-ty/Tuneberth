import 'dart:convert';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import 'package:path/path.dart' as p;

import '../../../app/app_theme.dart';
import '../../../shared/widgets/empty_state.dart';
import '../../../shared/widgets/track_list_tile.dart';
import '../../offline/domain/offline_downloads.dart';
import '../../offline/presentation/offline_download_action.dart';
import '../../playback/presentation/playback_coordinator.dart';
import '../data/local_audio_file_import.dart';
import '../data/m3u_playlist_service.dart';
import '../domain/music_playlist.dart';
import '../domain/track_search.dart';
import 'imported_audio_removal_dialog.dart';
import 'library_controller.dart';
import 'track_metadata_editor.dart';
import 'playlist_dialogs.dart';
import 'track_batch_bar.dart';

class PlaylistsPage extends StatefulWidget {
  const PlaylistsPage({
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
  State<PlaylistsPage> createState() => _PlaylistsPageState();
}

class _PlaylistsPageState extends State<PlaylistsPage> {
  int? _selectedPlaylistId;
  bool _isWorking = false;
  bool _choosingImportOptions = false;
  bool _isReordering = false;
  bool _batchBusy = false;
  final _search = TextEditingController();
  final _selection = TrackSelection();
  final _searchResults = TrackSearchCache();
  final _m3u = M3uPlaylistService();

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
        final playlists = widget.libraryController.playlists;
        final horizontal = widget.compact ? 16.0 : 28.0;

        MusicPlaylist? activePlaylist;
        if (_selectedPlaylistId != null) {
          activePlaylist = playlists
              .where((p) => p.id == _selectedPlaylistId)
              .firstOrNull;
          if (activePlaylist == null) {
            _selectedPlaylistId = null;
            _search.clear();
            _selection.clear();
            _batchBusy = false;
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
                  child: _buildPlaylistActions(context),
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
              child: _buildPlaylistActions(context),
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
                      onTap: () => setState(() {
                        _selectedPlaylistId = playlist.id;
                        _isReordering = false;
                        _search.clear();
                        _selection.clear();
                        _batchBusy = false;
                      }),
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
                              } else if (value == 'export') {
                                await _exportPlaylist(playlist);
                              } else if (value == 'delete') {
                                await widget.libraryController.deletePlaylist(
                                  playlist.id,
                                );
                              }
                            },
                            itemBuilder: (_) => const [
                              PopupMenuItem(
                                value: 'export',
                                child: Text('导出 M3U8'),
                              ),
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
    final allTracks = widget.libraryController.tracksForPlaylist(playlist);
    if (allTracks.isEmpty) {
      // A scan or another edit can remove the batch bar during admission.
      _selection.clear();
      _batchBusy = false;
    }
    final tracks = _isReordering
        ? allTracks
        : _searchResults.filter(allTracks, _search.text);
    _selection.reconcile(tracks);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: EdgeInsets.fromLTRB(horizontal, 0, horizontal, 12),
          child: Row(
            children: [
              IconButton(
                onPressed: _batchBusy
                    ? null
                    : () => setState(() {
                        _selectedPlaylistId = null;
                        _isReordering = false;
                        _search.clear();
                        _selection.clear();
                        _batchBusy = false;
                      }),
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
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.titleLarge
                          ?.copyWith(fontWeight: FontWeight.w700),
                    ),
                    Text(
                      _isReordering
                          ? '拖动手柄或使用菜单调整顺序'
                          : _search.text.trim().isEmpty
                          ? '${tracks.length} 首歌曲'
                          : '${tracks.length} / ${allTracks.length} 首歌曲',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: Theme.of(context).colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              if (tracks.isNotEmpty)
                FilledButton.icon(
                  onPressed: _batchBusy
                      ? null
                      : () => widget.playbackCoordinator.playQueue(tracks),
                  icon: const Icon(Icons.play_arrow_rounded),
                  label: Text(_search.text.trim().isEmpty ? '播放全部' : '播放结果'),
                ),
              if (_isReordering)
                IconButton(
                  key: const ValueKey('finish-playlist-reorder'),
                  tooltip: '完成排序',
                  onPressed: _isWorking
                      ? null
                      : () => setState(() => _isReordering = false),
                  icon: const Icon(Icons.check),
                )
              else
                PopupMenuButton<String>(
                  key: const ValueKey('playlist-detail-menu'),
                  tooltip: '歌单操作',
                  enabled: !_isWorking && !_batchBusy,
                  onSelected: (value) {
                    if (value == 'export') {
                      _exportPlaylist(playlist);
                    } else if (value == 'order') {
                      setState(() {
                        _isReordering = true;
                        _search.clear();
                        _selection.clear();
                        _batchBusy = false;
                      });
                    } else {
                      _sortPlaylist(playlist, value);
                    }
                  },
                  itemBuilder: (_) => [
                    const PopupMenuItem(
                      value: 'export',
                      child: Text('导出 M3U8'),
                    ),
                    if (allTracks.length > 1) ...[
                      const PopupMenuItem(
                        value: 'order',
                        child: Text('调整歌曲顺序'),
                      ),
                      const PopupMenuItem(value: 'title', child: Text('按歌名排序')),
                      const PopupMenuItem(
                        value: 'artist',
                        child: Text('按歌手排序'),
                      ),
                      const PopupMenuItem(
                        value: 'reverse',
                        child: Text('反转当前顺序'),
                      ),
                    ],
                  ],
                ),
            ],
          ),
        ),
        if (!_isReordering && allTracks.isNotEmpty) ...[
          Padding(
            padding: EdgeInsets.fromLTRB(horizontal, 0, horizontal, 12),
            child: Row(
              children: [
                Expanded(
                  child: TextField(
                    key: const ValueKey('playlist-track-search'),
                    controller: _search,
                    enabled: !_batchBusy,
                    decoration: InputDecoration(
                      hintText: '搜索此歌单',
                      prefixIcon: const Icon(Icons.search),
                      suffixIcon: _search.text.isEmpty
                          ? null
                          : IconButton(
                              tooltip: '清空歌单搜索',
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
                if (!_selection.active) ...[
                  const SizedBox(width: 8),
                  IconButton(
                    tooltip: '选择歌曲',
                    onPressed: tracks.isEmpty
                        ? null
                        : () => setState(() => _selection.active = true),
                    icon: const Icon(Icons.checklist),
                  ),
                ],
              ],
            ),
          ),
          if (_selection.active)
            Padding(
              padding: EdgeInsets.fromLTRB(
                horizontal - 8,
                0,
                horizontal - 8,
                8,
              ),
              child: TrackBatchBar(
                tracks: _selection.selected(tracks),
                visibleCount: tracks.length,
                library: widget.libraryController,
                playback: widget.playbackCoordinator,
                downloads: widget.downloads,
                removeFromPlaylistId: playlist.id,
                onSelectAll: () => setState(() => _selection.selectAll(tracks)),
                onClose: () => setState(_selection.clear),
                onCompleted: () => setState(_selection.clear),
                onBusyChanged: (busy) {
                  if (mounted) setState(() => _batchBusy = busy);
                },
              ),
            ),
        ],
        Expanded(
          child: tracks.isEmpty
              ? allTracks.isNotEmpty
                    ? EmptyState(
                        icon: Icons.search_off,
                        title: '此歌单中没有匹配的歌曲',
                        message: '换个关键词试试。',
                        actionLabel: '清空搜索',
                        onAction: () => setState(() => _search.clear()),
                      )
                    : EmptyState(
                        icon: Icons.music_note_outlined,
                        title: '这个歌单还没有歌曲',
                        message: '在音乐库中点击曲目右侧菜单即可添加到此歌单。',
                        actionLabel: '去音乐库添加',
                        onAction: widget.onBrowseLibrary,
                      )
              : _isReordering
              ? ReorderableListView.builder(
                  key: const ValueKey('playlist-reorder-list'),
                  padding: EdgeInsets.fromLTRB(horizontal, 0, horizontal, 24),
                  buildDefaultDragHandles: false,
                  onReorderItem: (oldIndex, newIndex) => _performOperation(
                    () => widget.libraryController.movePlaylistTrack(
                      playlist.id,
                      oldIndex,
                      newIndex,
                    ),
                  ),
                  itemCount: tracks.length,
                  itemBuilder: (context, index) {
                    final track = tracks[index];
                    return ListTile(
                      key: ValueKey('playlist-order-${track.id}'),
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
                      trailing: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          PopupMenuButton<String>(
                            tooltip: '移动歌曲',
                            enabled: !_isWorking,
                            onSelected: (value) => _performOperation(
                              () => widget.libraryController.movePlaylistTrack(
                                playlist.id,
                                index,
                                value == 'up' ? index - 1 : index + 1,
                              ),
                            ),
                            itemBuilder: (_) => [
                              if (index > 0)
                                const PopupMenuItem(
                                  value: 'up',
                                  child: Text('上移'),
                                ),
                              if (index < tracks.length - 1)
                                const PopupMenuItem(
                                  value: 'down',
                                  child: Text('下移'),
                                ),
                            ],
                          ),
                          ReorderableDragStartListener(
                            index: index,
                            enabled: !_isWorking,
                            child: const Tooltip(
                              message: '拖动排序',
                              child: SizedBox(
                                width: 48,
                                height: 48,
                                child: Icon(Icons.drag_handle),
                              ),
                            ),
                          ),
                        ],
                      ),
                    );
                  },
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
                      onEditMetadata: () => showTrackMetadataEditor(
                        context,
                        library: widget.libraryController,
                        track: track,
                      ),
                      editMetadataEnabled: widget.libraryController
                          .canEditMetadata(track),
                      selected: _selection.active
                          ? _selection.ids.contains(track.id)
                          : null,
                      onSelect: _batchBusy
                          ? null
                          : () => setState(() => _selection.toggle(track.id)),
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
                      onRemoveFromPlaylist: () => widget.libraryController
                          .removeTrackFromPlaylist(playlist.id, track.id),
                    );
                  },
                ),
        ),
      ],
    );
  }

  Widget _buildPlaylistActions(BuildContext context) => Wrap(
    spacing: 8,
    runSpacing: 8,
    children: [
      FilledButton.icon(
        key: const ValueKey('create-playlist-button'),
        onPressed: _isWorking ? null : () => _createPlaylist(context),
        icon: const Icon(Icons.add),
        label: const Text('新建歌单'),
      ),
      OutlinedButton.icon(
        key: const ValueKey('import-m3u-button'),
        onPressed: _isWorking ? null : _importPlaylist,
        icon: _isWorking && !_choosingImportOptions
            ? const SizedBox(
                width: 18,
                height: 18,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            : const Icon(Icons.file_open_outlined),
        label: const Text('导入 M3U'),
      ),
    ],
  );

  Future<void> _importPlaylist() => _performOperation(() async {
    final file = await FilePicker.pickFile(
      dialogTitle: '导入 M3U 歌单',
      type: FileType.custom,
      allowedExtensions: ['m3u', 'm3u8'],
    );
    if (file == null) return;
    final builder = BytesBuilder(copy: false);
    await for (final chunk in file.readAsByteStream()) {
      if (builder.length + chunk.length > M3uPlaylistService.maxBytes) {
        throw const FormatException('歌单文件不能超过 4 MB');
      }
      builder.add(chunk);
    }
    final document = _m3u.parseBytes(builder.takeBytes());
    final library = widget.libraryController;
    await library.initialize();
    final initialMatch = _m3u.match(
      document,
      library.rawTracks,
      playlistPath: file.path,
    );
    final localFiles = _m3u.localFilesToImport(
      document,
      library.rawTracks,
      playlistPath: file.path,
    );
    if (initialMatch.trackIds.isEmpty && localFiles.isEmpty) {
      _showMessage(
        '未找到可导入的歌曲（未匹配 ${initialMatch.unmatchedCount} 项）。请检查清单路径或先连接对应的音乐来源。',
      );
      return;
    }
    if (!mounted) return;
    M3uImportChoice? choice;
    setState(() => _choosingImportOptions = true);
    try {
      choice = await showM3uImportDialog(
        context,
        initialName: document.name.isEmpty
            ? p.basenameWithoutExtension(file.name)
            : document.name,
        matchedCount: initialMatch.trackIds.length,
        localFileCount: localFiles.length,
      );
    } finally {
      if (mounted) setState(() => _choosingImportOptions = false);
    }
    if (choice == null || !mounted) return;
    final operationEpoch = library.localOperationEpoch;
    LocalAudioImportResult? imported;
    if (choice.importLocalFiles && localFiles.isNotEmpty) {
      imported = await library.importLocalFiles(localFiles);
      if (imported.cancelledCount > 0 ||
          operationEpoch != library.localOperationEpoch) {
        _showMessage('本地文件导入已取消，未创建歌单。${imported.message}');
        return;
      }
    }
    final result = _m3u.match(
      document,
      library.rawTracks,
      playlistPath: file.path,
    );
    if (result.trackIds.isEmpty) {
      _showMessage(
        '未找到可添加到歌单的歌曲。${imported?.message ?? '请勾选本地文件导入或先将音乐添加到曲库。'}',
      );
      return;
    }
    int? id;
    try {
      id = await library.createPlaylistWithTracks(choice.name, result.trackIds);
    } catch (_) {
      _showMessage(
        (imported?.importedCount ?? 0) > 0
            ? '已将 ${imported!.importedCount} 首本地歌曲保存到曲库，但未能创建歌单，请重试。'
            : '未能创建歌单，请刷新曲库后重试。',
      );
      return;
    }
    if (!mounted || id == null) return;
    setState(() {
      _selectedPlaylistId = id;
      _isReordering = false;
    });
    _showMessage(
      '已导入歌单 ${result.trackIds.length} 首；未匹配 ${result.unmatchedCount} 项，忽略重复 ${result.duplicateCount} 项。'
      '${imported == null ? '' : imported.message}',
    );
  });

  Future<void> _exportPlaylist(MusicPlaylist playlist) =>
      _performOperation(() async {
        final tracks = widget.libraryController.tracksForPlaylist(playlist);
        final text = _m3u.export(playlist.name, tracks);
        final safeName = playlist.name
            .replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1F]'), '_')
            .trim();
        final saved = await FilePicker.saveFile(
          fileName: '${safeName.isEmpty ? 'playlist' : safeName}.m3u8',
          bytes: Uint8List.fromList(utf8.encode(text)),
          mimeType: 'audio/x-mpegurl',
          dialogTitle: '导出歌单',
        );
        if (saved != null) {
          _showMessage(
            tracks.any((track) => track.isCloud)
                ? '已导出；115 曲目需在 Tuneberth 同账号曲库中导入。'
                : '歌单已导出。',
          );
        }
      });

  Future<void> _sortPlaylist(MusicPlaylist playlist, String order) =>
      _performOperation(() async {
        final tracks = widget.libraryController
            .tracksForPlaylist(playlist)
            .toList();
        if (order == 'reverse') {
          await widget.libraryController.setPlaylistTrackOrder(
            playlist.id,
            tracks.reversed.map((track) => track.id).toList(),
          );
        } else {
          tracks.sort((a, b) {
            final primary =
                (order == 'artist' ? a.displayArtist : a.displayTitle)
                    .toLowerCase()
                    .compareTo(
                      (order == 'artist' ? b.displayArtist : b.displayTitle)
                          .toLowerCase(),
                    );
            return primary == 0 ? a.id.compareTo(b.id) : primary;
          });
          await widget.libraryController.setPlaylistTrackOrder(
            playlist.id,
            tracks.map((track) => track.id).toList(),
          );
        }
        _showMessage('歌曲顺序已保存。');
      });

  Future<void> _performOperation(Future<void> Function() operation) async {
    if (_isWorking) return;
    setState(() => _isWorking = true);
    try {
      await operation();
    } on FormatException catch (error) {
      _showMessage('歌单格式不支持：${error.message}');
    } catch (_) {
      _showMessage('歌单操作失败，请检查文件格式和访问权限后重试。');
    } finally {
      if (mounted) setState(() => _isWorking = false);
    }
  }

  void _showMessage(String message) {
    if (mounted) {
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text(message)));
    }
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
