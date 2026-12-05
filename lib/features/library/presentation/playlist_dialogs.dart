import 'package:flutter/material.dart';

import '../domain/music_playlist.dart';
import '../domain/music_track.dart';
import 'library_controller.dart';

final class M3uImportChoice {
  const M3uImportChoice({required this.name, required this.importLocalFiles});

  final String name;
  final bool importLocalFiles;
}

Future<M3uImportChoice?> showM3uImportDialog(
  BuildContext context, {
  required String initialName,
  required int matchedCount,
  required int localFileCount,
}) => showDialog<M3uImportChoice>(
  context: context,
  builder: (_) => _M3uImportDialog(
    initialName: initialName,
    matchedCount: matchedCount,
    localFileCount: localFileCount,
  ),
);

class _M3uImportDialog extends StatefulWidget {
  const _M3uImportDialog({
    required this.initialName,
    required this.matchedCount,
    required this.localFileCount,
  });

  final String initialName;
  final int matchedCount;
  final int localFileCount;

  @override
  State<_M3uImportDialog> createState() => _M3uImportDialogState();
}

class _M3uImportDialogState extends State<_M3uImportDialog> {
  late final _name = TextEditingController(text: widget.initialName);
  var _importLocalFiles = true;

  bool get _hasTracks =>
      widget.matchedCount > 0 ||
      (_importLocalFiles && widget.localFileCount > 0);
  bool get _canSubmit => _name.text.trim().isNotEmpty && _hasTracks;

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  void _submit() {
    final name = _name.text.trim();
    if (!_canSubmit) return;
    Navigator.of(context).pop(
      M3uImportChoice(
        name: name,
        importLocalFiles: _importLocalFiles && widget.localFileCount > 0,
      ),
    );
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    key: const ValueKey('m3u-import-options-dialog'),
    backgroundColor: Theme.of(context).colorScheme.surface,
    scrollable: true,
    title: const Text('导入歌单'),
    content: SizedBox(
      width: 360,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          TextField(
            key: const ValueKey('m3u-playlist-name'),
            controller: _name,
            autofocus: true,
            decoration: const InputDecoration(labelText: '歌单名称'),
            onChanged: (_) => setState(() {}),
            onSubmitted: (_) => _submit(),
          ),
          const SizedBox(height: 16),
          Text('已匹配曲库中的 ${widget.matchedCount} 首歌曲。'),
          if (widget.localFileCount > 0) ...[
            const SizedBox(height: 8),
            CheckboxListTile(
              key: const ValueKey('m3u-import-local-files'),
              contentPadding: EdgeInsets.zero,
              controlAffinity: ListTileControlAffinity.leading,
              value: _importLocalFiles,
              onChanged: (value) => setState(() => _importLocalFiles = value!),
              title: Text('同时导入 ${widget.localFileCount} 个本地音频文件'),
              subtitle: const Text('这些文件尚未加入曲库；只读取清单中明确列出的文件。'),
            ),
            if (!_hasTracks) const Text('请勾选本地音频文件，才能导入此歌单。'),
          ],
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.of(context).pop(),
        child: const Text('取消'),
      ),
      FilledButton(
        key: const ValueKey('confirm-import-m3u'),
        onPressed: _canSubmit ? _submit : null,
        child: const Text('导入'),
      ),
    ],
  );
}

Future<String?> showPlaylistNameDialog(
  BuildContext context, {
  required String title,
  String initialValue = '',
  String confirmLabel = '确定',
}) {
  return showDialog<String>(
    context: context,
    builder: (_) => _PlaylistNameDialog(
      title: title,
      initialValue: initialValue,
      confirmLabel: confirmLabel,
    ),
  );
}

class _PlaylistNameDialog extends StatefulWidget {
  const _PlaylistNameDialog({
    required this.title,
    required this.initialValue,
    required this.confirmLabel,
  });

  final String title;
  final String initialValue;
  final String confirmLabel;

  @override
  State<_PlaylistNameDialog> createState() => _PlaylistNameDialogState();
}

class _PlaylistNameDialogState extends State<_PlaylistNameDialog> {
  late final TextEditingController _controller;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(text: widget.initialValue);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() {
    final text = _controller.text.trim();
    if (text.isNotEmpty) {
      Navigator.of(context).pop(text);
    }
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(widget.title),
      content: TextField(
        controller: _controller,
        autofocus: true,
        decoration: const InputDecoration(hintText: '输入歌单名称'),
        onSubmitted: (_) => _submit(),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(onPressed: _submit, child: Text(widget.confirmLabel)),
      ],
    );
  }
}

Future<void> showAddToPlaylistDialog(
  BuildContext context, {
  required LibraryController libraryController,
  required MusicTrack track,
}) async {
  await showDialog<void>(
    context: context,
    builder: (dialogContext) {
      return AnimatedBuilder(
        animation: libraryController,
        builder: (context, _) {
          final playlists = libraryController.playlists;
          return AlertDialog(
            title: Text('添加到歌单 · ${track.displayTitle}'),
            content: SizedBox(
              width: 360,
              child: playlists.isEmpty
                  ? const Padding(
                      padding: EdgeInsets.symmetric(vertical: 12),
                      child: Text('还没有歌单，点击下方新建一个歌单。'),
                    )
                  : ListView.builder(
                      shrinkWrap: true,
                      itemCount: playlists.length,
                      itemBuilder: (context, index) {
                        final MusicPlaylist playlist = playlists[index];
                        final alreadyAdded = playlist.trackIds.contains(
                          track.id,
                        );
                        return ListTile(
                          leading: const Icon(Icons.queue_music_outlined),
                          title: Text(playlist.name),
                          subtitle: Text('${playlist.trackCount} 首歌曲'),
                          trailing: alreadyAdded
                              ? const Icon(Icons.check, size: 18)
                              : null,
                          onTap: () async {
                            await libraryController.addTrackToPlaylist(
                              playlist.id,
                              track.id,
                            );
                            if (dialogContext.mounted) {
                              Navigator.of(dialogContext).pop();
                            }
                          },
                        );
                      },
                    ),
            ),
            actions: [
              TextButton(
                onPressed: () async {
                  final name = await showPlaylistNameDialog(
                    dialogContext,
                    title: '新建歌单',
                    confirmLabel: '创建并添加',
                  );
                  if (name == null || name.isEmpty) return;
                  final createdId = await libraryController.createPlaylist(
                    name,
                  );
                  if (createdId != null) {
                    await libraryController.addTrackToPlaylist(
                      createdId,
                      track.id,
                    );
                  }
                  if (dialogContext.mounted) {
                    Navigator.of(dialogContext).pop();
                  }
                },
                child: const Text('新建歌单'),
              ),
              TextButton(
                onPressed: () => Navigator.of(dialogContext).pop(),
                child: const Text('关闭'),
              ),
            ],
          );
        },
      );
    },
  );
}

Future<bool> showAddTracksToPlaylistDialog(
  BuildContext context, {
  required LibraryController libraryController,
  required List<MusicTrack> tracks,
}) async {
  if (tracks.isEmpty) return false;
  return await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (_) => _AddTracksToPlaylistDialog(
          library: libraryController,
          ids: tracks.map((track) => track.id).toSet().toList(),
        ),
      ) ??
      false;
}

class _AddTracksToPlaylistDialog extends StatefulWidget {
  const _AddTracksToPlaylistDialog({required this.library, required this.ids});

  final LibraryController library;
  final List<String> ids;

  @override
  State<_AddTracksToPlaylistDialog> createState() =>
      _AddTracksToPlaylistDialogState();
}

class _AddTracksToPlaylistDialogState
    extends State<_AddTracksToPlaylistDialog> {
  bool _busy = false;
  String? _error;

  Future<void> _add(int? playlistId) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      if (playlistId != null) {
        await widget.library.addTracksToPlaylist(playlistId, widget.ids);
      } else {
        final name = await showPlaylistNameDialog(
          context,
          title: '新建歌单',
          confirmLabel: '创建并添加',
        );
        if (name == null) return;
        await widget.library.createPlaylistWithTracks(name, widget.ids);
      }
      if (mounted) Navigator.of(context).pop(true);
    } catch (_) {
      if (mounted) setState(() => _error = '未能保存到歌单，请刷新曲库后重试。');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_busy,
    child: AnimatedBuilder(
      animation: widget.library,
      builder: (context, _) {
        final playlists = widget.library.playlists;
        return AlertDialog(
          title: Text('添加 ${widget.ids.length} 首歌曲到歌单'),
          content: SizedBox(
            width: 360,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (playlists.isEmpty)
                  const Padding(
                    padding: EdgeInsets.symmetric(vertical: 12),
                    child: Text('还没有歌单，点击下方新建一个歌单。'),
                  )
                else
                  Flexible(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxHeight: 320),
                      child: ListView.builder(
                        shrinkWrap: true,
                        itemCount: playlists.length,
                        itemBuilder: (context, index) {
                          final playlist = playlists[index];
                          final existingIds = playlist.trackIds.toSet();
                          final count = widget.ids
                              .where(existingIds.contains)
                              .length;
                          return ListTile(
                            enabled: !_busy,
                            leading: const Icon(Icons.queue_music_outlined),
                            title: Text(
                              playlist.name,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                            ),
                            subtitle: Text(
                              '${playlist.trackCount} 首歌曲 · 所选已含 $count 首',
                            ),
                            trailing: count == widget.ids.length
                                ? const Icon(Icons.check, size: 18)
                                : null,
                            onTap: () => _add(playlist.id),
                          );
                        },
                      ),
                    ),
                  ),
                if (_busy) const LinearProgressIndicator(),
                if (_error != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 12),
                    child: Text(
                      _error!,
                      style: TextStyle(
                        color: Theme.of(context).colorScheme.error,
                      ),
                    ),
                  ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: _busy ? null : () => _add(null),
              child: const Text('新建歌单'),
            ),
            TextButton(
              onPressed: _busy ? null : () => Navigator.of(context).pop(false),
              child: const Text('取消'),
            ),
          ],
        );
      },
    ),
  );
}
