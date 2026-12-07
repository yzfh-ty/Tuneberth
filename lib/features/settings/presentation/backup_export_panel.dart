import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

/// Completes only after the destination acknowledges the archive write.
/// A null result means that the user cancelled the save dialog.
typedef BackupArchiveSaver = Future<String?> Function(
  Uint8List bytes,
  String fileName,
);

/// A self-contained export action. Capture owns the consistent application
/// snapshot; saving owns the native destination and must acknowledge its write.
class BackupExportPanel extends StatefulWidget {
  const BackupExportPanel({
    super.key,
    required this.captureArchive,
    this.saveArchive,
  });

  final Future<Uint8List> Function() captureArchive;
  final BackupArchiveSaver? saveArchive;

  @override
  State<BackupExportPanel> createState() => _BackupExportPanelState();
}

enum _ExportStage { idle, capturing, saving }

class _BackupExportPanelState extends State<BackupExportPanel> {
  _ExportStage _stage = _ExportStage.idle;
  String? _message;
  bool _failed = false;

  bool get _busy => _stage != _ExportStage.idle;

  static Future<String?> _save(Uint8List bytes, String fileName) async {
    // file_picker 13 writes the supplied bytes on Windows, Linux and Android
    // before completing this Future. In particular, an Android content URI is
    // an acknowledged document write, not a filesystem path to write again.
    final destination = await FilePicker.saveFile(
      dialogTitle: '导出用户数据',
      fileName: fileName,
      bytes: bytes,
    );
    return destination?.toString();
  }

  Future<void> _export() async {
    if (_busy) return;
    final capture = widget.captureArchive;
    final save = widget.saveArchive ?? _save;
    final now = DateTime.now();
    final date = [
      now.year.toString().padLeft(4, '0'),
      now.month.toString().padLeft(2, '0'),
      now.day.toString().padLeft(2, '0'),
    ].join('-');
    setState(() {
      _stage = _ExportStage.capturing;
      _message = null;
      _failed = false;
    });
    try {
      final bytes = await capture();
      if (!mounted) return;
      setState(() => _stage = _ExportStage.saving);
      final destination = await save(bytes, 'Tuneberth-$date.tuneberth');
      if (!mounted) return;
      if (destination != null && destination.trim().isNotEmpty) {
        _message = '用户数据已导出，请妥善保管备份文件。';
      }
    } catch (_) {
      if (!mounted) return;
      _failed = true;
      _message = _stage == _ExportStage.capturing
          ? '备份数据未能生成，请稍后重试。'
          : '备份文件未能保存，请检查目标位置后重试。';
    } finally {
      if (mounted) setState(() => _stage = _ExportStage.idle);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final secondary = theme.textTheme.bodySmall?.copyWith(
      color: theme.colorScheme.onSurfaceVariant,
    );
    final label = switch (_stage) {
      _ExportStage.idle => '导出用户数据',
      _ExportStage.capturing => '正在生成备份…',
      _ExportStage.saving => '正在保存备份…',
    };
    return Column(
      key: const ValueKey('backup-export-panel'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '用户数据备份',
          style: theme.textTheme.titleMedium?.copyWith(
            fontWeight: FontWeight.w600,
          ),
        ),
        const SizedBox(height: 8),
        Text('导出收藏、歌单、播放历史、歌词偏移和设置。', style: secondary),
        const SizedBox(height: 4),
        Text('不包含音频文件和登录凭据。', style: secondary),
        const SizedBox(height: 16),
        FilledButton.icon(
          key: const ValueKey('backup-export-button'),
          onPressed: _busy ? null : _export,
          style: _busy
              ? FilledButton.styleFrom(
                  disabledForegroundColor: theme.colorScheme.onSurfaceVariant,
                )
              : null,
          icon: _busy
              ? SizedBox.square(
                  dimension: 18,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                )
              : const Icon(Icons.save_alt_outlined, size: 20),
          label: Text(label),
        ),
        if (_message != null) ...[
          const SizedBox(height: 12),
          Semantics(
            liveRegion: true,
            child: Text(
              _message!,
              key: ValueKey(
                _failed ? 'backup-export-error' : 'backup-export-success',
              ),
              style: _failed
                  ? secondary?.copyWith(color: theme.colorScheme.error)
                  : secondary,
            ),
          ),
        ],
      ],
    );
  }
}
