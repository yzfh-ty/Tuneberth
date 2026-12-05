import 'dart:async';

import 'package:flutter/material.dart';

import '../domain/crossfade_control.dart';
import 'crossfade_controller.dart';

/// Follows the existing audio-settings panels and publishes confirmed values.
class CrossfadePanel extends StatelessWidget {
  const CrossfadePanel({super.key, this.controller});

  final CrossfadeController? controller;

  static String _durationLabel(Duration duration) {
    final fraction = (duration.inMicroseconds % Duration.microsecondsPerSecond)
        .toString()
        .padLeft(6, '0')
        .replaceFirst(RegExp(r'0+$'), '');
    return '${duration.inSeconds}${fraction.isEmpty ? '' : '.$fraction'} 秒';
  }

  @override
  Widget build(BuildContext context) {
    final target = controller;
    return ListenableBuilder(
      listenable: target ?? const _NoChanges(),
      builder: (context, _) {
        final theme = Theme.of(context);
        final settings = target?.settings ?? const CrossfadeSettings();
        final supported = target?.supported ?? false;
        final busy = target?.busy ?? false;
        final canEdit = supported && !busy;
        final error = supported ? target?.errorMessage : null;
        final durations = <Duration>{
          for (final seconds in [1, 2, 3, 4, 5, 6, 8, 10, 12])
            Duration(seconds: seconds),
          settings.duration,
        }.toList()..sort();
        final secondary = theme.textTheme.bodySmall?.copyWith(
          color: theme.colorScheme.onSurfaceVariant,
        );
        return Column(
          key: const ValueKey('crossfade-panel'),
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    '交叉淡化',
                    style: theme.textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                if (busy) ...[
                  const SizedBox.square(
                    dimension: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                  const SizedBox(width: 8),
                  Text('应用中…', style: theme.textTheme.bodySmall),
                ],
              ],
            ),
            const SizedBox(height: 8),
            Text(
              supported
                  ? '下一首提前淡入，上一首逐渐淡出。当前仅支持 Windows 本机文件；云端与 Android 文件授权来源仍使用普通衔接。'
                  : '交叉淡化当前仅在 Windows 本机文件播放中开放，其他平台仍使用普通衔接。',
              key: const ValueKey('crossfade-description'),
              style: secondary,
            ),
            if (supported && target?.capability.outputVerified != true) ...[
              const SizedBox(height: 8),
              Text(
                '实验功能 · 不同输出设备的效果可能不同，默认关闭。',
                key: const ValueKey('crossfade-experimental'),
                style: secondary,
              ),
            ],
            SwitchListTile(
              key: const ValueKey('crossfade-enabled'),
              contentPadding: EdgeInsets.zero,
              title: const Text('启用交叉淡化'),
              value: settings.enabled,
              onChanged: canEdit
                  ? (value) => unawaited(
                      target!.update(settings.copyWith(enabled: value)),
                    )
                  : null,
            ),
            const SizedBox(height: 8),
            DropdownButtonFormField<Duration>(
              key: ValueKey(
                'crossfade-duration-${settings.duration.inMicroseconds}',
              ),
              initialValue: settings.duration,
              isExpanded: true,
              decoration: const InputDecoration(labelText: '重叠时长'),
              items: [
                for (final duration in durations)
                  DropdownMenuItem(
                    value: duration,
                    child: Text(_durationLabel(duration)),
                  ),
              ],
              onChanged: canEdit
                  ? (value) {
                      if (value != null) {
                        unawaited(
                          target!.update(settings.copyWith(duration: value)),
                        );
                      }
                    }
                  : null,
            ),
            if (error != null) ...[
              const SizedBox(height: 12),
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(
                    Icons.info_outline,
                    size: 20,
                    color: theme.colorScheme.error,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(error, key: const ValueKey('crossfade-error')),
                  ),
                ],
              ),
              Wrap(
                spacing: 8,
                children: [
                  TextButton(
                    key: const ValueKey('crossfade-retry'),
                    onPressed: canEdit
                        ? () => unawaited(target!.retry())
                        : null,
                    child: const Text('重试'),
                  ),
                  TextButton(
                    key: const ValueKey('crossfade-disable-after-error'),
                    onPressed: canEdit
                        ? () => unawaited(
                            target!.update(settings.copyWith(enabled: false)),
                          )
                        : null,
                    child: const Text('关闭交叉淡化'),
                  ),
                ],
              ),
            ],
          ],
        );
      },
    );
  }
}

final class _NoChanges implements Listenable {
  const _NoChanges();
  @override
  void addListener(VoidCallback listener) {}
  @override
  void removeListener(VoidCallback listener) {}
}
