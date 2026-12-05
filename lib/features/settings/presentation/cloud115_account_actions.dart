import 'package:flutter/material.dart';

import '../../../core/auth/cloud115_account.dart';

/// Keeps account controls available until logout has durably acknowledged its
/// revocation. Clearing the cached cloud library is a separate, later action.
class Cloud115AccountActions extends StatefulWidget {
  const Cloud115AccountActions({
    super.key,
    required this.authSession,
    required this.isSyncing,
    required this.onConnect,
    required this.onPickFolder,
    required this.onSync,
    required this.clearCloudData,
  });

  final Cloud115Account authSession;
  final bool isSyncing;
  final VoidCallback onConnect;
  final VoidCallback onPickFolder;
  final VoidCallback onSync;
  final Future<void> Function() clearCloudData;

  @override
  State<Cloud115AccountActions> createState() => _Cloud115AccountActionsState();
}

class _Cloud115AccountActionsState extends State<Cloud115AccountActions> {
  bool _disconnecting = false;

  Future<void> _disconnect() async {
    if (_disconnecting || widget.authSession.isDisconnecting) return;
    ScaffoldMessenger.of(context).hideCurrentSnackBar();
    setState(() => _disconnecting = true);
    final session = widget.authSession;
    final clearCloudData = widget.clearCloudData;
    try {
      final disconnect = session.disconnect();
      final epoch = session.sessionEpoch;
      await disconnect;
      if (session.sessionEpoch != epoch || session.disconnectPending) return;
      try {
        await clearCloudData();
      } catch (_) {
        _message('账号已断开，但未能清理缓存的网盘曲库。请重新打开听泊后检查。');
      }
    } catch (_) {
      _message('尚未确认清除登录信息，请点击“重试断开”。');
    } finally {
      if (mounted) setState(() => _disconnecting = false);
    }
  }

  void _message(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: widget.authSession,
    builder: (context, _) {
      final session = widget.authSession;
      final busy = _disconnecting || session.isDisconnecting;
      final pending = session.disconnectPending || busy;
      return Wrap(
        spacing: 8,
        runSpacing: 8,
        children: [
          if (pending)
            OutlinedButton(
              key: const ValueKey('retry-disconnect-115-button'),
              onPressed: busy ? null : _disconnect,
              child: Text(busy ? '正在断开…' : '重试断开'),
            )
          else ...[
            if (session.status == AuthStatus.error && session.hasCredentials)
              OutlinedButton(
                onPressed: session.restore,
                child: const Text('重试恢复'),
              ),
            if (!session.isConnected)
              OutlinedButton(
                key: const ValueKey('connect-115-button'),
                onPressed: widget.onConnect,
                child: const Text('连接账号'),
              )
            else ...[
              OutlinedButton(
                onPressed: widget.isSyncing ? null : widget.onPickFolder,
                child: const Text('选择目录'),
              ),
              FilledButton(
                onPressed: widget.isSyncing ? null : widget.onSync,
                child: Text(widget.isSyncing ? '同步中…' : '同步网盘'),
              ),
              TextButton(
                key: const ValueKey('disconnect-115-button'),
                onPressed: _disconnect,
                child: const Text('断开'),
              ),
            ],
          ],
        ],
      );
    },
  );
}
