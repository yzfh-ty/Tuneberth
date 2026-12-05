import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import '../../library/domain/local_folder_relocation.dart';
import '../../library/presentation/library_controller.dart';

typedef LocalFolderRelocator = Future<LocalFolderRelocationOutcome?> Function(
  String oldRoot,
  String newRoot,
);
typedef LocalRelocationFolderPicker = Future<String?> Function();

/// Keeps the native picker and confirmation single-flight without changing the
/// surrounding settings page. The application owns the actual transaction.
class LocalFolderRelocationButton extends StatefulWidget {
  const LocalFolderRelocationButton({
    super.key,
    required this.folder,
    required this.enabled,
    required this.relocate,
    this.pickFolder,
  });

  final String folder;
  final bool enabled;
  final LocalFolderRelocator relocate;
  final LocalRelocationFolderPicker? pickFolder;

  @override
  State<LocalFolderRelocationButton> createState() =>
      _LocalFolderRelocationButtonState();
}

class _LocalFolderRelocationButtonState
    extends State<LocalFolderRelocationButton> {
  bool _working = false;

  static Future<String?> _pickFolder() async {
    final selected = await FilePicker.pickDirectory(dialogTitle: '选择音乐文件夹的新位置');
    return selected == null
        ? null
        : selected.isScheme('file')
        ? selected.toFilePath()
        : selected.toString();
  }

  Future<void> _relocate() async {
    if (_working || !widget.enabled) return;
    final messenger = ScaffoldMessenger.of(context);
    final oldRoot = widget.folder;
    final relocate = widget.relocate;
    setState(() => _working = true);
    try {
      final newRoot = await (widget.pickFolder ?? _pickFolder)();
      if (!mounted ||
          !widget.enabled ||
          newRoot == null ||
          newRoot.trim().isEmpty) {
        return;
      }
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          key: const ValueKey('local-folder-relocation-confirmation'),
          backgroundColor: Theme.of(dialogContext).colorScheme.surface,
          scrollable: true,
          title: const Text('重新定位音乐文件夹？'),
          content: SizedBox(
            width: 480,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                const Text('原位置'),
                const SizedBox(height: 4),
                SelectableText(oldRoot),
                const SizedBox(height: 16),
                const Text('新位置'),
                const SizedBox(height: 4),
                SelectableText(newRoot),
                const SizedBox(height: 20),
                const Text(
                  '听泊会按原相对路径核对每首已入库歌曲的大小和内容，全部一致后更新索引，'
                  '保留收藏、歌单、播放记录、歌词偏移和队列。\n\n'
                  '应用不会搬动或删除音频文件。缺少文件、内容变化或位置冲突时，原有来源会保留。',
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              key: const ValueKey('confirm-local-folder-relocation'),
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: const Text('核对并更新位置'),
            ),
          ],
        ),
      );
      if (confirmed != true) return;
      final outcome = await relocate(oldRoot, newRoot);
      if (messenger.mounted) {
        messenger.showSnackBar(
          SnackBar(content: Text(outcome?.message ?? '已取消重新定位，原有音乐来源已保留。')),
        );
      }
    } catch (error) {
      if (messenger.mounted) {
        messenger.showSnackBar(
          SnackBar(
            content: Text(
              error is LocalFolderRelocationException
                  ? error.message
                  : '未能重新定位音乐文件夹，请检查文件和访问权限后重试。',
            ),
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _working = false);
    }
  }

  @override
  Widget build(BuildContext context) => TextButton.icon(
    onPressed: widget.enabled && !_working ? _relocate : null,
    icon: const Icon(Icons.drive_file_move_outlined, size: 18),
    label: const Text('重新定位'),
  );
}
