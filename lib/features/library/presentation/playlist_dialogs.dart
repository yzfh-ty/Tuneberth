import 'package:flutter/material.dart';

import '../domain/music_playlist.dart';
import '../domain/music_track.dart';
import 'library_controller.dart';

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
