import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import '../data/offline_directory_coordinator.dart';
import 'offline_directory_controller.dart';

/// Reuses the settings page's Material typography, spacing and button styles.
class OfflineDirectoryPanel extends StatefulWidget {
  const OfflineDirectoryPanel({
    super.key,
    required this.controller,
    this.pickParentDirectory,
    this.enabled = true,
  });

  final OfflineDirectoryController controller;
  final Future<String?> Function()? pickParentDirectory;
  final bool enabled;

  @override
  State<OfflineDirectoryPanel> createState() => _OfflineDirectoryPanelState();
}

class _OfflineDirectoryPanelState extends State<OfflineDirectoryPanel> {
  bool _working = false;
  String? _error;

  Future<void> _run(Future<void> Function() action) async {
    if (!widget.enabled || _working || widget.controller.busy) return;
    setState(() {
      _working = true;
      _error = null;
    });
    try {
      await action();
    } on OfflineDirectoryException catch (error) {
      if (mounted) setState(() => _error = error.message);
    } catch (_) {
      if (mounted) {
        setState(() {
          _error = '目录计划未能保存。请确认文件夹可读写、空间充足且未被其他实例使用后重试。';
        });
      }
    } finally {
      if (mounted) setState(() => _working = false);
    }
  }

  Future<void> _choose() => _run(() async {
    final picker = widget.pickParentDirectory;
    String? path;
    if (picker != null) {
      path = await picker();
    } else {
      final selected = await FilePicker.pickDirectory(
        dialogTitle: '选择离线音乐保存位置',
      );
      if (selected == null) return;
      if (!selected.isScheme('file')) {
        throw const OfflineDirectoryException('请选择本机可写的文件夹');
      }
      path = selected.toFilePath();
    }
    if (path == null || !mounted || !widget.enabled) return;
    await widget.controller.selectParentDirectory(path);
  });

  @override
  void didUpdateWidget(covariant OfflineDirectoryPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(widget.controller, oldWidget.controller)) {
      _error = null;
    }
  }

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final theme = Theme.of(context);
        final secondary = theme.textTheme.bodySmall?.copyWith(
          color: theme.colorScheme.onSurfaceVariant,
        );
        final disabled =
            !widget.enabled ||
            _working ||
            controller.busy ||
            !controller.configurationValid;
        final pending = controller.pendingPlan;
        return Column(
          key: const ValueKey('offline-directory-panel'),
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    '下载目录',
                    style: theme.textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                if (_working || controller.busy)
                  const SizedBox.square(
                    dimension: 16,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      semanticsLabel: '正在保存目录计划',
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 8),
            Text('当前目录', style: secondary),
            const SizedBox(height: 4),
            SelectableText(
              controller.activePath,
              key: const ValueKey('offline-directory-current'),
              style: theme.textTheme.bodyMedium,
            ),
            if (pending != null) ...[
              const SizedBox(height: 16),
              Text('重启后迁移到', style: secondary),
              const SizedBox(height: 4),
              SelectableText(
                pending.targetPath,
                key: const ValueKey('offline-directory-pending'),
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: theme.colorScheme.primary,
                ),
              ),
            ],
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                if (pending == null) ...[
                  OutlinedButton.icon(
                    key: const ValueKey('offline-directory-choose'),
                    onPressed: disabled ? null : _choose,
                    icon: const Icon(Icons.folder_open_outlined),
                    label: const Text('更改目录'),
                  ),
                  if (!controller.isDefaultLocation)
                    TextButton(
                      key: const ValueKey('offline-directory-default'),
                      onPressed: disabled
                          ? null
                          : () => _run(controller.restoreDefaultDirectory),
                      child: const Text('迁回默认目录'),
                    ),
                ] else
                  OutlinedButton(
                    key: const ValueKey('offline-directory-cancel'),
                    onPressed: disabled
                        ? null
                        : () => _run(controller.cancelPending),
                    child: const Text('取消迁移'),
                  ),
              ],
            ),
            const SizedBox(height: 8),
            Text(
              '选择文件夹后，会使用其中的“${OfflineDirectoryCoordinator.managedDirectoryName}”专用子目录。重启时复制并校验，歌曲的收藏、歌单和历史保持。迁移期间需要额外空间，旧副本会保留。当前无法预先确认磁盘剩余空间，复制失败时继续使用原目录。',
              style: secondary,
            ),
            if (controller.retainedSourcePaths.isNotEmpty) ...[
              const SizedBox(height: 16),
              Text('保留的旧副本', style: secondary),
              for (final path in controller.retainedSourcePaths)
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: SelectableText(path, style: secondary),
                ),
              const SizedBox(height: 4),
              Text('这些副本仍占用磁盘空间，请确认新目录可用后再处理。', style: secondary),
            ],
            if (controller.warning != null || _error != null) ...[
              const SizedBox(height: 12),
              Text(
                _error ?? controller.warning!,
                key: const ValueKey('offline-directory-error'),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.error,
                ),
              ),
            ],
          ],
        );
      },
    );
  }
}
