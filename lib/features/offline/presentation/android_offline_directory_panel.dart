import 'dart:async';

import 'package:flutter/material.dart';

import '../domain/android_offline_storage.dart';
import '../domain/offline_downloads.dart';
import '../domain/offline_media_store.dart';
import 'android_offline_directory_controller.dart';

class AndroidOfflineDirectoryPanel extends StatelessWidget {
  const AndroidOfflineDirectoryPanel({
    super.key,
    required this.controller,
    this.applyThroughHost,
  });
  final AndroidOfflineDirectoryController controller;
  final AndroidOfflineStorageApply? applyThroughHost;

  String _location(OfflineMediaStoreDescriptor? store) =>
      store == null ? '应用私有离线目录' : store.nativeStore!.treeUri;

  Future<void> _run(BuildContext context, Future<void> Function() work) async {
    try {
      await work();
    } catch (_) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(context)
        ..removeCurrentSnackBar()
        ..showSnackBar(const SnackBar(content: Text('目录操作未完成，请刷新检查后重试。')));
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: controller,
    builder: (context, _) {
      final state = controller.snapshot;
      final plan = state?.pending;
      final valid =
          state?.configurationValid == true &&
          controller.connectionState == OfflineConnectionState.ready;
      final disabled = !valid || controller.busy;
      final retryRecovery =
          plan != null &&
          (state?.recoveryRequired == true ||
              (plan.target == state?.active &&
                  plan.targetGeneration == state?.storageGeneration));
      final secondary = Theme.of(context).textTheme.bodySmall
          ?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant);
      return Column(
        key: const ValueKey('android-offline-directory-panel'),
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  '下载目录',
                  style: Theme.of(context).textTheme.titleMedium,
                ),
              ),
              if (controller.busy || controller.refreshing)
                const SizedBox.square(
                  dimension: 16,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    semanticsLabel: '正在处理离线目录',
                  ),
                ),
            ],
          ),
          const SizedBox(height: 8),
          Text('当前目录', style: secondary),
          const SizedBox(height: 4),
          SelectableText(
            state == null || !valid ? '目录状态尚未确认' : _location(state.active),
            key: const ValueKey('android-offline-directory-current'),
          ),
          if (plan != null) ...[
            const SizedBox(height: 16),
            Text(retryRecovery ? '迁移恢复待确认' : '待迁移到', style: secondary),
            const SizedBox(height: 4),
            SelectableText(
              _location(plan.target),
              key: const ValueKey('android-offline-directory-pending'),
            ),
          ],
          if (state?.health == AndroidOfflineStorageHealth.unavailable) ...[
            const SizedBox(height: 8),
            Text('该目录暂时不可访问。下载记录、收藏、歌单和历史仍保留；请重新授权或重试读取。', style: secondary),
          ],
          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              if (plan == null) ...[
                OutlinedButton.icon(
                  key: const ValueKey('android-offline-directory-choose'),
                  onPressed: disabled
                      ? null
                      : () => unawaited(_run(context, controller.chooseStore)),
                  icon: const Icon(Icons.folder_open_outlined),
                  label: Text(
                    state?.health == AndroidOfflineStorageHealth.unavailable &&
                            state?.active != null
                        ? '重新授权目录'
                        : '更改目录',
                  ),
                ),
                if (state?.active != null)
                  TextButton(
                    key: const ValueKey('android-offline-directory-private'),
                    onPressed: disabled
                        ? null
                        : () => unawaited(
                            _run(context, controller.restorePrivateStore),
                          ),
                    child: const Text('迁回应用私有目录'),
                  ),
              ] else ...[
                OutlinedButton(
                  key: const ValueKey('android-offline-directory-apply'),
                  onPressed:
                      !controller.canApply ||
                          (applyThroughHost ?? controller.applyThroughHost) ==
                              null
                      ? null
                      : () => unawaited(
                          _run(
                            context,
                            () => controller.applyPlan(
                              throughHost: applyThroughHost,
                            ),
                          ),
                        ),
                  child: Text(retryRecovery ? '重试迁移恢复' : '开始迁移'),
                ),
                if (!retryRecovery)
                  TextButton(
                    key: const ValueKey('android-offline-directory-cancel'),
                    onPressed: disabled
                        ? null
                        : () => unawaited(_run(context, controller.cancelPlan)),
                    child: const Text('取消迁移计划'),
                  ),
              ],
              TextButton(
                key: const ValueKey('android-offline-directory-refresh'),
                onPressed: controller.busy || controller.refreshing
                    ? null
                    : () => unawaited(
                        _run(
                          context,
                          () => controller.refresh(checkHealth: true),
                        ),
                      ),
                child: const Text('刷新状态'),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            '所选目录需要持久读写授权，听泊会使用专用子目录保存经过校验的离线音频。选择后先保存迁移计划；开始迁移会暂停播放和下载，完成后保留歌曲身份与关联。未完成的下载不会自动恢复已暂停或取消的任务。',
            style: secondary,
          ),
          if (state?.retained.isNotEmpty == true) ...[
            const SizedBox(height: 16),
            Text('保留的旧目录', style: secondary),
            for (final store in state!.retained)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: SelectableText(_location(store), style: secondary),
              ),
          ],
          if (controller.warning != null) ...[
            const SizedBox(height: 12),
            Text(
              controller.warning!,
              key: const ValueKey('android-offline-directory-warning'),
              style: Theme.of(context).textTheme.bodySmall
                  ?.copyWith(color: Theme.of(context).colorScheme.error),
            ),
          ],
        ],
      );
    },
  );
}
