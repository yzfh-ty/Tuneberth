import 'package:flutter/material.dart';

import '../../playback/presentation/playback_coordinator.dart';
import '../data/local_audio_file_import.dart';
import '../domain/music_track.dart';
import 'library_controller.dart';

/// Removes explicit imports from the catalog while retaining the source files.
/// The repository rechecks membership after confirmation; callers must prune
/// only the identities that the actual transaction removed.
Future<bool> showRemoveImportedAudioDialog(
  BuildContext context, {
  required LibraryController library,
  required PlaybackCoordinator playback,
  required Iterable<MusicTrack> tracks,
  VoidCallback? onConfirmed,
}) async {
  final selected = <String, MusicTrack>{
    for (final track in tracks)
      if (!track.isTemporary && LocalAudioFileImport.isStandalone(track))
        track.id: track,
  };
  if (selected.isEmpty || !context.mounted) return false;
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      key: const ValueKey('remove-imported-audio-dialog'),
      backgroundColor: Theme.of(dialogContext).colorScheme.surface,
      scrollable: true,
      title: const Text('从曲库移除？'),
      content: Text(
        '${selected.length == 1 ? '“${selected.values.single.displayTitle}”' : '所选 ${selected.length} 首歌曲'}'
        '将从曲库、收藏、歌单和播放队列中移除，播放历史也会清除。\n\n'
        '原音频文件会保留。重新打开文件或扫描其所在音乐目录后，可再次加入曲库。',
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(dialogContext).pop(false),
          child: const Text('取消'),
        ),
        FilledButton(
          key: const ValueKey('confirm-remove-imported-audio'),
          onPressed: () => Navigator.of(dialogContext).pop(true),
          child: const Text('移除'),
        ),
      ],
    ),
  );
  if (confirmed != true) return false;
  onConfirmed?.call();

  Set<String> removed;
  try {
    removed = await library.removeImportedLocalTracks(selected.keys);
  } catch (_) {
    if (context.mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('未能从曲库移除，请刷新曲库后重试。')));
    }
    return false;
  }

  var queueUpdated = true;
  try {
    // Finish this application operation even when a successful catalog reload
    // unmounts the row, a collection, or the last selected batch bar.
    await playback.removeTracksFromQueue(removed);
  } catch (_) {
    queueUpdated = false;
  }
  if (context.mounted) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          removed.isEmpty
              ? '所选歌曲已移除或不再是独立导入文件，请刷新曲库。'
              : !queueUpdated
              ? '已从曲库移除 ${removed.length} 首，原文件已保留；播放队列更新未完成，请重新打开播放器。'
              : '已从曲库移除 ${removed.length} 首，原文件已保留。',
        ),
      ),
    );
  }
  return removed.isNotEmpty;
}
