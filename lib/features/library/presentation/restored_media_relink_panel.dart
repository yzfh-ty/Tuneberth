import 'package:flutter/material.dart';

import '../domain/media_content_verification.dart';
import '../domain/music_track.dart';
import '../data/media_relink_service.dart';
import 'library_controller.dart';
import '../../playback/presentation/playback_coordinator.dart';

/// Actionable recovery for restored songs whose old device/account source no
/// longer grants playback. Targets must already be indexed in the current app.
class RestoredMediaRelinkPanel extends StatefulWidget {
  const RestoredMediaRelinkPanel({
    super.key,
    required this.library,
    required this.playback,
  });

  final LibraryController library;
  final PlaybackCoordinator playback;

  @override
  State<RestoredMediaRelinkPanel> createState() =>
      _RestoredMediaRelinkPanelState();
}

class _RestoredMediaRelinkPanelState extends State<RestoredMediaRelinkPanel> {
  String? _busyTrackId;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final missingTracks = widget.library.restoredTracks;
    if (missingTracks.isEmpty) return const SizedBox.shrink();
    return Card(
      key: const ValueKey('restored-media-relink-panel'),
      margin: EdgeInsets.zero,
      child: ExpansionTile(
        key: const ValueKey('restored-media-relink-expansion'),
        initiallyExpanded: true,
        leading: Icon(
          Icons.link_off_outlined,
          color: theme.colorScheme.tertiary,
        ),
        title: Text('有 ${missingTracks.length} 首恢复歌曲待重新关联'),
        subtitle: const Text('为歌曲选择当前设备或 115 曲库中的原始音频'),
        childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
        children: [
          for (final track in missingTracks)
            _MissingTrackRow(
              track: track,
              candidates: widget.library.matchingMediaRelinkCandidates(track),
              busy: _busyTrackId == track.id,
              anyBusy: _busyTrackId != null,
              onSelect: (target) => _relink(track, target),
            ),
          if (missingTracks.any(
            (track) =>
                widget.library.matchingMediaRelinkCandidates(track).isEmpty,
          ))
            Padding(
              padding: const EdgeInsets.fromLTRB(8, 8, 8, 4),
              child: Text(
                '列表为空时，请先在“设置 → 音乐来源”扫描本地文件夹或同步 115 曲库。',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ),
        ],
      ),
    );
  }

  Future<void> _relink(MusicTrack missing, MusicTrack target) async {
    if (_busyTrackId != null || !mounted) return;
    setState(() => _busyTrackId = missing.id);
    MediaRelinkPreview? preview;
    var committed = false;
    try {
      preview = await widget.library.prepareMediaRelink(missing, target);
      if (!mounted) return;
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => _RelinkConfirmationDialog(preview: preview!),
      );
      if (confirmed != true || !mounted) return;
      await widget.library.commitMediaRelink(preview);
      committed = true;
      await widget.playback.applyRestoredTrackRelinks({missing.id: target});
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('已重新关联：${missing.displayTitle}')),
        );
      }
    } catch (error) {
      if (mounted) {
        final message = switch (error) {
          MediaContentVerificationException() => error.message,
          MediaRelinkException() => error.message,
          _ => '重新关联未能完成，请刷新曲库后重试。',
        };
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(message)));
      }
    } finally {
      if (preview != null && !committed) {
        await widget.library.cancelMediaRelink(preview);
      }
      if (mounted) setState(() => _busyTrackId = null);
    }
  }
}

class _MissingTrackRow extends StatelessWidget {
  const _MissingTrackRow({
    required this.track,
    required this.candidates,
    required this.busy,
    required this.anyBusy,
    required this.onSelect,
  });

  final MusicTrack track;
  final List<MusicTrack> candidates;
  final bool busy;
  final bool anyBusy;
  final ValueChanged<MusicTrack> onSelect;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return ListTile(
      key: ValueKey('restored-media-row-${track.id}'),
      contentPadding: EdgeInsets.zero,
      leading: const Icon(Icons.music_note_outlined),
      title: Text(
        track.displayTitle,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      subtitle: Text(
        candidates.isEmpty
            ? '尚未找到内容指纹相同的已入库歌曲'
            : '找到 ${candidates.length} 首内容指纹相同的候选歌曲',
        maxLines: 2,
        style: theme.textTheme.bodySmall,
      ),
      trailing: busy
          ? const SizedBox(
              width: 24,
              height: 24,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : TextButton(
              key: ValueKey('relink-track-${track.id}'),
              onPressed: anyBusy || candidates.isEmpty
                  ? null
                  : () => _chooseCandidate(context),
              child: const Text('核对并关联'),
            ),
    );
  }

  Future<void> _chooseCandidate(BuildContext context) async {
    final MusicTrack? selected;
    if (candidates.length == 1) {
      selected = candidates.single;
    } else {
      selected = await showDialog<MusicTrack>(
        context: context,
        builder: (context) => SimpleDialog(
          title: const Text('选择匹配的当前曲目'),
          children: [
            for (final candidate in candidates)
              SimpleDialogOption(
                key: ValueKey('relink-candidate-${candidate.id}'),
                onPressed: () => Navigator.of(context).pop(candidate),
                child: ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(candidate.displayTitle),
                  subtitle: Text(
                    '${_sourceLabel(candidate)} · ${candidate.fileName.isEmpty ? candidate.extension.toUpperCase() : candidate.fileName}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ),
          ],
        ),
      );
    }
    if (selected != null) onSelect(selected);
  }
}

class _RelinkConfirmationDialog extends StatelessWidget {
  const _RelinkConfirmationDialog({required this.preview});

  final MediaRelinkPreview preview;

  @override
  Widget build(BuildContext context) {
    final target = preview.selectedTarget;
    return AlertDialog(
      key: const ValueKey('media-relink-confirmation'),
      title: const Text('确认重新关联'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text('已完整读取并核对音频内容。确认后，收藏、歌单、历史和播放队列将继续使用这条歌曲记录。'),
          const SizedBox(height: 16),
          Text('备份中的歌曲：${preview.missingTrack.displayTitle}'),
          const SizedBox(height: 8),
          Text('当前匹配来源：${target.displayTitle}'),
          Text(
            '${_sourceLabel(target)} · ${target.fileName.isEmpty ? target.extension.toUpperCase() : target.fileName}',
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: const Text('取消'),
        ),
        FilledButton.icon(
          key: const ValueKey('confirm-media-relink'),
          onPressed: () => Navigator.of(context).pop(true),
          icon: const Icon(Icons.link),
          label: const Text('确认关联'),
        ),
      ],
    );
  }
}

String _sourceLabel(MusicTrack track) => switch (track.sourceType) {
  MusicSourceType.local =>
    Uri.tryParse(track.filePath)?.scheme == 'content' ? 'Android 文档' : '本地文件',
  MusicSourceType.cloud115 => '115 网盘',
  MusicSourceType.offline => '离线副本',
  MusicSourceType.unresolved => '待重新关联',
};
