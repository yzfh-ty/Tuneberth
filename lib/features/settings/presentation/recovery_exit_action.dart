import 'dart:async';

import 'package:flutter/material.dart';

/// The process owner supplies the complete drain and native exit operation.
/// Failure keeps this action visible, even after ordinary controls retire.
class RecoveryExitAction extends StatefulWidget {
  const RecoveryExitAction({
    super.key,
    required this.onExit,
    required this.buttonKey,
    required this.errorKey,
    this.failureMessage = '资源关闭尚未确认，请重试退出。已保存的资料会保留。',
  });

  final Future<void> Function() onExit;
  final Key buttonKey;
  final Key errorKey;
  final String failureMessage;

  @override
  State<RecoveryExitAction> createState() => _RecoveryExitActionState();
}

class _RecoveryExitActionState extends State<RecoveryExitAction> {
  bool _busy = false;
  bool _failed = false;

  Future<void> _exit() async {
    if (_busy) return;
    final exit = widget.onExit;
    setState(() {
      _busy = true;
      _failed = false;
    });
    try {
      await exit();
    } catch (_) {
      if (mounted) setState(() => _failed = true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => Column(
    mainAxisSize: MainAxisSize.min,
    children: [
      OutlinedButton(
        key: widget.buttonKey,
        onPressed: _busy ? null : () => unawaited(_exit()),
        child: Text(
          _busy
              ? '正在退出…'
              : _failed
              ? '重试退出'
              : '退出播放器',
        ),
      ),
      if (_failed) ...[
        const SizedBox(height: 8),
        Semantics(
          liveRegion: true,
          child: Text(
            widget.failureMessage,
            key: widget.errorKey,
            textAlign: TextAlign.center,
            style: Theme.of(context).textTheme.bodyMedium,
          ),
        ),
      ],
    ],
  );
}
