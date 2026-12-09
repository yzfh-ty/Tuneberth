import 'dart:async';

import 'package:flutter/material.dart';

import '../../../app/app_runtime_host.dart';
import '../../../app/app_theme.dart';
import '../../../core/backup/backup_restore_service.dart';
import 'recovery_exit_action.dart';

/// Process-owned restore work remains visible after the old AppShell retires.
/// This surface holds no graph-local controllers or route state.
class BackupRestorePage extends StatelessWidget {
  const BackupRestorePage({super.key, required this.runtime, this.onExit});

  final AppRuntimeHost runtime;
  final Future<void> Function()? onExit;

  static Future<void> _invoke(Future<Object> Function() operation) async {
    try {
      await operation();
    } catch (_) {
      // The runtime preserves the exact failed stage and publishes its state.
      // Do not show a second dialog, raw exception or graph-owned snackbar.
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: runtime,
    builder: (context, _) {
      final phase = runtime.phase;
      final awaiting = phase == AppRuntimePhase.awaitingRestoreConfirmation;
      final failed = phase == AppRuntimePhase.restoreFailed;
      final closing =
          phase == AppRuntimePhase.closing || phase == AppRuntimePhase.closed;
      final preview = runtime.restorePreview;
      final failure = runtime.restoreFailure;
      final canConfirm = awaiting && preview != null;
      final canCancel = runtime.canCancelRestore;
      final hasActions = canConfirm || failed || canCancel;
      final theme = Theme.of(context);

      return PopScope(
        canPop: false,
        child: Scaffold(
          key: const ValueKey('backup-restore-page'),
          appBar: AppBar(
            automaticallyImplyLeading: false,
            title: const Text('恢复用户数据'),
          ),
          body: SafeArea(
            top: false,
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 760),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Expanded(
                      child: SingleChildScrollView(
                        key: const ValueKey('backup-restore-content'),
                        padding: const EdgeInsets.fromLTRB(24, 24, 24, 32),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            _RestoreHeading(
                              phase: phase,
                              closeFailed: runtime.closeFailure != null,
                            ),
                            if (awaiting && preview != null) ...[
                              const SizedBox(height: 24),
                              _PreviewSummary(preview: preview),
                              const SizedBox(height: 24),
                              Text(
                                preview.alreadyApplied
                                    ? '此备份已恢复过，本次不会重复合并，也不会重新覆盖后续修改的设置。'
                                    : '保留现有曲库，合并备份中的收藏、歌单和播放历史。备份中的可移植设置与播放队列将恢复。',
                                style: theme.textTheme.bodyMedium,
                              ),
                              const SizedBox(height: 12),
                              Text(
                                '音频文件、登录凭据、目录授权和下载任务不在备份中。恢复的歌曲需要重新关联当前设备或当前账号的来源。',
                                style: theme.textTheme.bodyMedium?.copyWith(
                                  color: theme.colorScheme.onSurfaceVariant,
                                ),
                              ),
                              const SizedBox(height: 20),
                              const _PausedNotice(),
                            ],
                            if ((awaiting || failed) && failure != null) ...[
                              const SizedBox(height: 24),
                              _RestoreError(error: failure),
                            ],
                            if (failed) ...[
                              const SizedBox(height: 16),
                              Text(
                                canCancel
                                    ? '可以重试当前步骤，或取消恢复并重新打开当前曲库。'
                                    : '已保存的恢复进度会保留。请重试当前步骤，应用会继续处理同一次恢复。',
                                style: theme.textTheme.bodyMedium?.copyWith(
                                  color: theme.colorScheme.onSurfaceVariant,
                                ),
                              ),
                            ],
                            if (onExit != null && (failed || closing)) ...[
                              const SizedBox(height: 24),
                              RecoveryExitAction(
                                onExit: onExit!,
                                buttonKey: const ValueKey(
                                  'backup-restore-exit',
                                ),
                                errorKey: const ValueKey(
                                  'backup-restore-exit-error',
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                    ),
                    if (hasActions)
                      Padding(
                        padding: const EdgeInsets.fromLTRB(24, 12, 24, 20),
                        child: _RestoreActions(
                          primary: canConfirm
                              ? FilledButton.icon(
                                  key: const ValueKey('backup-restore-confirm'),
                                  onPressed: () {
                                    unawaited(_invoke(runtime.confirmRestore));
                                  },
                                  icon: const Icon(Icons.restore_outlined),
                                  label: const Text('确认恢复'),
                                )
                              : failed
                              ? FilledButton.icon(
                                  key: const ValueKey('backup-restore-retry'),
                                  onPressed: () {
                                    unawaited(_invoke(runtime.retryRestore));
                                  },
                                  icon: const Icon(Icons.refresh),
                                  label: const Text('重试当前步骤'),
                                )
                              : null,
                          secondary: canCancel
                              ? OutlinedButton(
                                  key: const ValueKey('backup-restore-cancel'),
                                  onPressed: () {
                                    unawaited(_invoke(runtime.cancelRestore));
                                  },
                                  child: const Text('取消恢复并返回'),
                                )
                              : null,
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
    },
  );
}

class _RestoreHeading extends StatelessWidget {
  const _RestoreHeading({required this.phase, this.closeFailed = false});

  final AppRuntimePhase phase;
  final bool closeFailed;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final (title, detail, busy) = switch (phase) {
      AppRuntimePhase.awaitingRestoreConfirmation => (
        '确认恢复此备份',
        '以下是等待当前操作结束后核对的最终预览。',
        false,
      ),
      AppRuntimePhase.restoreFailed => ('恢复暂未完成', '当前步骤未能确认完成，请查看下方提示。', false),
      AppRuntimePhase.applyingDeviceStorage => (
        '正在应用离线目录',
        '正在核验音频并重新接入曲库。',
        true,
      ),
      AppRuntimePhase.deviceStorageFailed => (
        '离线目录迁移暂未完成',
        '请继续同一迁移或重新接入步骤。',
        false,
      ),
      AppRuntimePhase.restoring => (
        '正在重建播放器',
        '正在完成数据处理并重新打开曲库。完成前请保持应用开启。',
        true,
      ),
      AppRuntimePhase.closing =>
        closeFailed
            ? ('退出尚未完成', '资源关闭尚未确认，请重试退出。已保存的恢复进度会保留。', false)
            : ('正在安全关闭', '正在保存已接收的操作并释放播放器资源。', true),
      AppRuntimePhase.closed => ('播放器已关闭', '恢复流程已结束，可以关闭窗口。', false),
      AppRuntimePhase.ready => ('播放器已就绪', '正在返回曲库，播放保持暂停。', false),
      AppRuntimePhase.starting => ('正在启动播放器', '正在读取当前曲库，请稍候。', true),
      AppRuntimePhase.preparingRestore => (
        '正在准备最终预览',
        '正在等待当前操作结束并核对备份。完成前请保持应用开启。',
        true,
      ),
    };
    return Semantics(
      liveRegion: true,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            title,
            key: const ValueKey('backup-restore-status'),
            style: theme.textTheme.headlineSmall?.copyWith(
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 12),
          Text(
            detail,
            style: theme.textTheme.bodyMedium?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
          if (busy) ...[
            const SizedBox(height: 24),
            LinearProgressIndicator(semanticsLabel: title),
          ],
        ],
      ),
    );
  }
}

class _PreviewSummary extends StatelessWidget {
  const _PreviewSummary({required this.preview});

  final BackupRestorePreview preview;

  static String _date(int milliseconds) {
    final date = DateTime.fromMillisecondsSinceEpoch(milliseconds).toLocal();
    String two(int number) => number.toString().padLeft(2, '0');
    return '${date.year}-${two(date.month)}-${two(date.day)} '
        '${two(date.hour)}:${two(date.minute)}';
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final metrics = [
      ('曲目', preview.trackCount),
      ('歌单', preview.playlistCount),
      ('收藏', preview.favoriteCount),
      ('历史记录', preview.historyCount),
      ('队列条目', preview.sessionEntryCount),
    ];
    return Container(
      key: const ValueKey('backup-restore-preview'),
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        color: theme.colorScheme.surface,
        borderRadius: BorderRadius.circular(AppTheme.cornerRadius),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '备份创建于 ${_date(preview.createdAtMillis)}',
            key: const ValueKey('backup-restore-created-at'),
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 20),
          LayoutBuilder(
            builder: (context, constraints) {
              final columns = constraints.maxWidth >= 500 ? 3 : 2;
              final itemWidth =
                  (constraints.maxWidth - 20 * (columns - 1)) / columns;
              return Wrap(
                spacing: 20,
                runSpacing: 20,
                children: [
                  for (final (label, count) in metrics)
                    SizedBox(
                      width: itemWidth,
                      child: Semantics(
                        label: '$label $count',
                        excludeSemantics: true,
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              '$count',
                              style: theme.textTheme.headlineSmall?.copyWith(
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            const SizedBox(height: 4),
                            Text(
                              label,
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: theme.colorScheme.onSurfaceVariant,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                ],
              );
            },
          ),
        ],
      ),
    );
  }
}

class _PausedNotice extends StatelessWidget {
  const _PausedNotice();

  @override
  Widget build(BuildContext context) => Row(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      const Icon(Icons.pause_circle_outline, size: 20),
      const SizedBox(width: 10),
      Expanded(
        child: Text(
          '恢复后保持暂停，点击播放后才会读取音频。',
          style: Theme.of(context).textTheme.bodyMedium,
        ),
      ),
    ],
  );
}

class _RestoreError extends StatelessWidget {
  const _RestoreError({required this.error});

  final Object error;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final message = error is BackupRestoreException
        ? (error as BackupRestoreException).message
        : '恢复步骤未能完成。请检查应用存储空间后重试；原有文件不会因此删除。';
    return Semantics(
      liveRegion: true,
      child: Row(
        key: const ValueKey('backup-restore-error'),
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Icons.error_outline, size: 20, color: theme.colorScheme.error),
          const SizedBox(width: 10),
          Expanded(child: Text(message, style: theme.textTheme.bodyMedium)),
        ],
      ),
    );
  }
}

class _RestoreActions extends StatelessWidget {
  const _RestoreActions({required this.primary, required this.secondary});

  final Widget? primary;
  final Widget? secondary;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final stacked =
          constraints.maxWidth < 520 ||
          MediaQuery.textScalerOf(context).scale(14) > 18;
      final children = [?primary, ?secondary];
      if (stacked) {
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 12,
          children: children,
        );
      }
      return Row(spacing: 12, children: children);
    },
  );
}
