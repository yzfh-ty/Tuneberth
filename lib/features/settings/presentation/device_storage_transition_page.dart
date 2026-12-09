import 'dart:async';

import 'package:flutter/material.dart';

import '../../../app/app_runtime_host.dart';
import 'recovery_exit_action.dart';

/// Keeps retired graph controls out of reach while the process-owned storage
/// attempt and its exact recovery capability remain available for retry.
class DeviceStorageTransitionPage extends StatelessWidget {
  const DeviceStorageTransitionPage({
    super.key,
    required this.runtime,
    this.onExit,
  });
  final AppRuntimeHost runtime;
  final Future<void> Function()? onExit;

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: runtime,
    builder: (context, _) {
      final failed = runtime.phase == AppRuntimePhase.deviceStorageFailed;
      final closing =
          runtime.phase == AppRuntimePhase.closing ||
          runtime.phase == AppRuntimePhase.closed;
      return PopScope(
        canPop: false,
        child: Scaffold(
          body: SafeArea(
            child: Center(
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(24),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 560),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (!failed && !closing)
                        const CircularProgressIndicator(
                          semanticsLabel: '正在迁移离线目录',
                        )
                      else
                        Icon(
                          Icons.folder_outlined,
                          size: 48,
                          color: Theme.of(context).colorScheme.primary,
                        ),
                      const SizedBox(height: 24),
                      Text(
                        closing && runtime.closeFailure != null
                            ? '退出尚未完成'
                            : closing
                            ? '播放器正在退出'
                            : failed
                            ? '离线目录迁移尚未完成'
                            : '正在应用离线目录',
                        textAlign: TextAlign.center,
                        style: Theme.of(context).textTheme.headlineSmall,
                      ),
                      const SizedBox(height: 16),
                      Text(
                        runtime.closeFailure != null
                            ? '请重试退出。迁移记录与音频仍保留。'
                            : failed
                            ? '已保存的任务与曲库已保留。重试会继续同一迁移或重新接入阶段，完成后播放保持暂停。'
                            : '正在等待播放与下载资源关闭、核验音频并重新接入曲库。完成后播放保持暂停。',
                        textAlign: TextAlign.center,
                      ),
                      if (failed && !closing) ...[
                        const SizedBox(height: 24),
                        FilledButton(
                          key: const ValueKey('retry-device-storage'),
                          onPressed: () => unawaited(
                            runtime.retryDeviceStorage().then<void>(
                              (_) {},
                              onError: (Object _, StackTrace _) {},
                            ),
                          ),
                          child: const Text('重试迁移'),
                        ),
                        if (runtime.canReauthorizeDeviceStorage) ...[
                          const SizedBox(height: 16),
                          OutlinedButton.icon(
                            key: const ValueKey('reauthorize-device-storage'),
                            onPressed: () => unawaited(
                              runtime.reauthorizeDeviceStorage().then<void>(
                                (_) {},
                                onError: (Object _, StackTrace _) {},
                              ),
                            ),
                            icon: const Icon(Icons.folder_open_outlined),
                            label: const Text('重新授权原目录并重试'),
                          ),
                          const SizedBox(height: 8),
                          const Text(
                            '目录失权时，请依次选择原来的源目录和目标目录。取消选择会保留同一迁移计划。',
                            textAlign: TextAlign.center,
                          ),
                        ],
                      ],
                      if (onExit != null && (failed || closing)) ...[
                        const SizedBox(height: 24),
                        RecoveryExitAction(
                          onExit: onExit!,
                          buttonKey: const ValueKey('exit-device-storage'),
                          errorKey: const ValueKey('exit-device-storage-error'),
                          failureMessage: '资源关闭尚未确认，请重试退出。迁移记录与音频仍保留。',
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    },
  );
}
