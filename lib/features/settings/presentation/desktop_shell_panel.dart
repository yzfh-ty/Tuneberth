import 'dart:async';

import 'package:flutter/material.dart';

import '../../../app/desktop_shell_controller.dart';

class DesktopShellPanel extends StatelessWidget {
  const DesktopShellPanel({super.key, required this.controller});
  final DesktopShellController controller;

  Future<void> _run(
    BuildContext context,
    Future<void> Function() action,
  ) async {
    try {
      await action();
    } catch (_) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(context)
        ..removeCurrentSnackBar()
        ..showSnackBar(const SnackBar(content: Text('操作未完成，请检查托盘状态后重试。')));
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: controller,
    builder: (context, _) {
      final busy = controller.saving || controller.exiting;
      final status = controller.initializing
          ? '正在连接系统托盘…'
          : controller.available
          ? '可从托盘显示窗口、控制播放或退出听泊。'
          : '系统托盘暂不可用，关闭窗口将退出听泊。';
      return Card(
        key: const ValueKey('desktop-shell-panel'),
        margin: EdgeInsets.zero,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(8, 8, 8, 16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              ListTile(
                leading: const Icon(Icons.desktop_windows_outlined),
                title: const Text('桌面后台播放'),
                subtitle: Text(status),
              ),
              SwitchListTile.adaptive(
                key: const ValueKey('close-to-tray-switch'),
                title: const Text('关闭窗口后继续播放'),
                subtitle: const Text('仅在托盘可用时生效；托盘消失时会自动显示窗口。'),
                value: controller.closeToTray,
                onChanged:
                    busy || (!controller.available && !controller.closeToTray)
                    ? null
                    : (value) => unawaited(
                        _run(context, () => controller.setCloseToTray(value)),
                      ),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    if (!controller.available)
                      OutlinedButton(
                        key: const ValueKey('retry-desktop-tray'),
                        onPressed: busy || controller.initializing
                            ? null
                            : () => unawaited(
                                _run(context, controller.retryTray),
                              ),
                        child: const Text('重试托盘'),
                      ),
                    OutlinedButton(
                      key: const ValueKey('hide-to-tray'),
                      onPressed: busy || !controller.canHideToTray
                          ? null
                          : () =>
                                unawaited(_run(context, controller.hideToTray)),
                      child: const Text('隐藏到托盘'),
                    ),
                    OutlinedButton(
                      key: const ValueKey('exit-desktop-player'),
                      onPressed: controller.exiting
                          ? null
                          : () => unawaited(
                              _run(context, controller.requestExit),
                            ),
                      child: const Text('退出听泊'),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      );
    },
  );
}
