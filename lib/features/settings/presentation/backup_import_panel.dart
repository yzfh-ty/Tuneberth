import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../../../core/backup/backup_archive.dart';
import '../../../core/backup/backup_archive_import.dart';

/// Selection and bounded reading leave the current graph usable. Only a valid
/// archive accepted by the host transitions to the graph-independent preview.
class BackupImportPanel extends StatefulWidget {
  const BackupImportPanel({
    super.key,
    required this.pickArchive,
    required this.prepareRestore,
  });

  final Future<Uint8List?> Function() pickArchive;
  final Future<void> Function(Uint8List bytes) prepareRestore;

  @override
  State<BackupImportPanel> createState() => _BackupImportPanelState();
}

class _BackupImportPanelState extends State<BackupImportPanel> {
  var _busy = false;
  String? _error;

  Future<void> _pickAndPrepare() async {
    if (_busy) return;
    final pick = widget.pickArchive;
    final prepare = widget.prepareRestore;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final bytes = await pick();
      if (!mounted || bytes == null) return;
      await prepare(bytes);
    } catch (error) {
      if (!mounted) return;
      _error = switch (error) {
        BackupArchiveException() => error.message,
        BackupArchiveImportException() => error.message,
        _ => '备份暂时无法预览，请检查文件后重试。',
      };
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final secondary = theme.textTheme.bodySmall?.copyWith(
      color: theme.colorScheme.onSurfaceVariant,
    );
    return Column(
      key: const ValueKey('backup-import-panel'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '从备份恢复',
          style: theme.textTheme.titleMedium?.copyWith(
            fontWeight: FontWeight.w600,
          ),
        ),
        const SizedBox(height: 8),
        Text('选择 Tuneberth 备份，核对内容后再确认恢复。', style: secondary),
        const SizedBox(height: 4),
        Text('预览期间会暂停播放和编辑；取消后返回当前曲库。', style: secondary),
        const SizedBox(height: 16),
        OutlinedButton.icon(
          key: const ValueKey('backup-import-button'),
          onPressed: _busy ? null : _pickAndPrepare,
          icon: _busy
              ? SizedBox.square(
                  dimension: 18,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                )
              : const Icon(Icons.settings_backup_restore, size: 20),
          label: Text(_busy ? '正在读取备份…' : '选择备份并预览'),
        ),
        if (_error != null) ...[
          const SizedBox(height: 12),
          Semantics(
            liveRegion: true,
            child: Text(
              _error!,
              key: const ValueKey('backup-import-error'),
              style: secondary?.copyWith(color: theme.colorScheme.error),
            ),
          ),
        ],
      ],
    );
  }
}
