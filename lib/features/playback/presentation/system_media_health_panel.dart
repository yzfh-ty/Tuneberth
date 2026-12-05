import 'package:flutter/material.dart';

import '../domain/system_media_health.dart';

/// Shows OS integration health independently from the audio playback engine.
class SystemMediaHealthPanel extends StatefulWidget {
  const SystemMediaHealthPanel({
    super.key,
    required this.health,
    required this.onReconnect,
    required this.onRepublish,
  });

  final SystemMediaHealth? health;
  final Future<void> Function() onReconnect;
  final Future<void> Function() onRepublish;

  @override
  State<SystemMediaHealthPanel> createState() => _SystemMediaHealthPanelState();
}

class _SystemMediaHealthPanelState extends State<SystemMediaHealthPanel> {
  bool _recovering = false;

  Future<void> _recover(Future<void> Function() action) async {
    final health = widget.health;
    if (_recovering ||
        health == null ||
        health.isBusy ||
        health.status == SystemMediaStatus.closed) {
      return;
    }
    setState(() => _recovering = true);
    try {
      await action();
    } catch (_) {
      // The session publishes a safe health message. Native exception text
      // must never leak through a settings callback or an unhandled Future.
    } finally {
      if (mounted) setState(() => _recovering = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final health = widget.health;
    if (health == null || health.status == SystemMediaStatus.closed) {
      return const SizedBox.shrink();
    }
    final theme = Theme.of(context);
    final busy = health.isBusy || _recovering;
    final icon = health.hasError
        ? Icons.info_outline
        : health.status == SystemMediaStatus.ready
        ? Icons.check_circle_outline
        : Icons.settings_remote_outlined;
    return Column(
      key: const ValueKey('system-media-health-panel'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        ListTile(
          contentPadding: EdgeInsets.zero,
          minLeadingWidth: 24,
          leading: Icon(
            icon,
            color: health.hasError
                ? theme.colorScheme.error
                : theme.colorScheme.onSurfaceVariant,
          ),
          title: Text(
            '系统媒体控制',
            style: theme.textTheme.titleMedium?.copyWith(
              fontWeight: FontWeight.w600,
            ),
          ),
          subtitle: Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text(
              health.message,
              key: const ValueKey('system-media-health-message'),
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ),
          trailing: busy
              ? const SizedBox.square(
                  dimension: 20,
                  child: CircularProgressIndicator(
                    key: ValueKey('system-media-health-progress'),
                    strokeWidth: 2,
                    semanticsLabel: '正在更新系统媒体控制',
                  ),
                )
              : null,
        ),
        if (health.canReconnect || health.canRepublish)
          Padding(
            padding: const EdgeInsets.only(left: 40, top: 8),
            child: Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                if (health.canReconnect)
                  OutlinedButton(
                    key: const ValueKey('system-media-reconnect'),
                    onPressed: busy ? null : () => _recover(widget.onReconnect),
                    child: const Text('重新连接系统媒体'),
                  ),
                if (health.canRepublish)
                  OutlinedButton(
                    key: const ValueKey('system-media-republish'),
                    onPressed: busy ? null : () => _recover(widget.onRepublish),
                    child: const Text('重新发送播放信息'),
                  ),
              ],
            ),
          ),
      ],
    );
  }
}
