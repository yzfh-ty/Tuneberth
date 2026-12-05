import 'dart:async';

import 'package:flutter/material.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../../../core/auth/cloud115_account.dart';
import '../../../core/network/open115_config.dart';
import '../../../core/network/open115_models.dart';

/// Dialog supporting both 115 OpenAPI PKCE QR authorization (defaulting to
/// OpenList's AppID `100197303`) and direct Refresh/Access Token import.
Future<bool> showCloud115AuthDialog(
  BuildContext context, {
  required Cloud115Account authSession,
  required Future<void> Function(String appId) onSaveAppId,
}) async {
  final result = await showDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (_) =>
        _Cloud115AuthDialog(authSession: authSession, onSaveAppId: onSaveAppId),
  );
  return result ?? false;
}

class _Cloud115AuthDialog extends StatefulWidget {
  const _Cloud115AuthDialog({
    required this.authSession,
    required this.onSaveAppId,
  });

  final Cloud115Account authSession;
  final Future<void> Function(String appId) onSaveAppId;

  @override
  State<_Cloud115AuthDialog> createState() => _Cloud115AuthDialogState();
}

class _Cloud115AuthDialogState extends State<_Cloud115AuthDialog> {
  int _modeIndex = 0; // 0 = QR PKCE, 1 = Token import
  late final TextEditingController _appIdController;
  final TextEditingController _refreshTokenController = TextEditingController();
  final TextEditingController _accessTokenController = TextEditingController();

  Open115DeviceCode? _deviceCode;
  String _statusText = '准备生成 115 授权二维码…';
  bool _loading = false;
  bool _isError = false;
  bool _disposed = false;
  int _pollGeneration = 0;

  @override
  void initState() {
    super.initState();
    _appIdController = TextEditingController(text: widget.authSession.appId);
    unawaited(_startQrFlow());
  }

  @override
  void dispose() {
    _disposed = true;
    _pollGeneration++;
    _appIdController.dispose();
    _refreshTokenController.dispose();
    _accessTokenController.dispose();
    widget.authSession.cancelAuthorizing();
    super.dispose();
  }

  Future<void> _startQrFlow() async {
    final generation = ++_pollGeneration;
    final appId = _appIdController.text.trim().isEmpty
        ? Open115Config.defaultAppId
        : _appIdController.text.trim();
    await widget.onSaveAppId(appId);

    if (_disposed || generation != _pollGeneration) return;
    setState(() {
      _loading = true;
      _isError = false;
      _deviceCode = null;
      _statusText = '正在向 115 请求授权二维码 (AppID: $appId)…';
    });

    try {
      final code = await widget.authSession.startQrAuth(appIdOverride: appId);
      if (_disposed || generation != _pollGeneration) return;
      setState(() {
        _deviceCode = code;
        _loading = false;
        _isError = false;
        _statusText = '请使用 115 App 扫描二维码授权';
      });
      unawaited(_pollLoop(code, generation));
    } catch (error) {
      if (_disposed || generation != _pollGeneration) return;
      setState(() {
        _loading = false;
        _isError = true;
        _statusText = error.toString();
      });
    }
  }

  Future<void> _pollLoop(Open115DeviceCode code, int generation) async {
    while (!_disposed && generation == _pollGeneration && _modeIndex == 0) {
      try {
        final status = await widget.authSession.pollQrStatus(code);
        if (_disposed || generation != _pollGeneration) return;

        switch (status.kind) {
          case Open115QrStatusKind.waiting:
            setState(() {
              _isError = false;
              _statusText = '等待 115 App 扫码…';
            });
            await Future<void>.delayed(const Duration(seconds: 2));
          case Open115QrStatusKind.scanned:
            setState(() {
              _isError = false;
              _statusText = '已扫码，请在 115 App 上点击确认授权';
            });
            await Future<void>.delayed(const Duration(seconds: 2));
          case Open115QrStatusKind.confirmed:
            setState(() {
              _loading = true;
              _isError = false;
              _statusText = '授权已确认，正在换取令牌…';
            });
            await widget.authSession.completeQrAuth(code);
            if (_disposed || generation != _pollGeneration) return;
            if (mounted) {
              Navigator.of(context).pop(true);
            }
            return;
          case Open115QrStatusKind.expired:
            setState(() {
              _isError = true;
              _statusText = '二维码已过期，请点击刷新重新生成';
            });
            return;
          case Open115QrStatusKind.cancelled:
            setState(() {
              _isError = true;
              _statusText = '已在手机端取消授权，可点击刷新重试';
            });
            return;
        }
      } catch (error) {
        if (_disposed || generation != _pollGeneration) return;
        setState(() {
          _isError = true;
          _statusText = '检查扫码状态失败：$error';
        });
        await Future<void>.delayed(const Duration(seconds: 3));
      }
    }
  }

  Future<void> _submitTokens() async {
    final refresh = _refreshTokenController.text.trim();
    final access = _accessTokenController.text.trim();
    if (refresh.isEmpty && access.isEmpty) {
      setState(() {
        _isError = true;
        _statusText = '请填写 Refresh Token（可从 OpenList 获取）';
      });
      return;
    }

    setState(() {
      _loading = true;
      _isError = false;
      _statusText = '正在验证并连接 115 账号…';
    });

    try {
      await widget.authSession.signInWithTokens(
        accessToken: access,
        refreshToken: refresh,
      );
      if (mounted) {
        Navigator.of(context).pop(true);
      }
    } catch (error) {
      if (_disposed) return;
      setState(() {
        _loading = false;
        _isError = true;
        _statusText = error.toString();
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return AlertDialog(
      title: const Text('连接 115 网盘'),
      content: SizedBox(
        width: 420,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SegmentedButton<int>(
                segments: const [
                  ButtonSegment(value: 0, label: Text('扫码授权 (OpenAPI)')),
                  ButtonSegment(value: 1, label: Text('导入 Token')),
                ],
                selected: {_modeIndex},
                onSelectionChanged: (selection) {
                  final next = selection.first;
                  setState(() {
                    _modeIndex = next;
                    _isError = false;
                  });
                  if (next == 0) {
                    unawaited(_startQrFlow());
                  } else {
                    _pollGeneration++;
                  }
                },
              ),
              const SizedBox(height: 16),
              if (_modeIndex == 0) ...[
                TextField(
                  controller: _appIdController,
                  decoration: const InputDecoration(
                    labelText: '115 OpenAPI AppID',
                    helperText:
                        '默认使用 OpenList 的 AppID (${Open115Config.defaultAppId})',
                  ),
                ),
                const SizedBox(height: 16),
                Center(
                  child: Container(
                    width: 220,
                    height: 220,
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: Colors.white,
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: _loading || _deviceCode == null
                        ? const Center(child: CircularProgressIndicator())
                        : QrImageView(
                            data: _deviceCode!.qrCodeContent,
                            backgroundColor: Colors.white,
                          ),
                  ),
                ),
                const SizedBox(height: 12),
                Text(
                  _statusText,
                  textAlign: TextAlign.center,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: _isError
                        ? theme.colorScheme.error
                        : theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ] else ...[
                TextField(
                  controller: _refreshTokenController,
                  minLines: 2,
                  maxLines: 4,
                  decoration: const InputDecoration(
                    labelText: 'Refresh Token（必填）',
                    hintText: '粘贴从 OpenList 或 115 开放平台获取的 refresh_token',
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: _accessTokenController,
                  minLines: 1,
                  maxLines: 3,
                  decoration: const InputDecoration(
                    labelText: 'Access Token（可选，留空将自动刷新）',
                  ),
                ),
                if (_statusText.isNotEmpty) ...[
                  const SizedBox(height: 12),
                  Text(
                    _statusText,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: _isError
                          ? theme.colorScheme.error
                          : theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ],
            ],
          ),
        ),
      ),
      actions: [
        if (_modeIndex == 0)
          TextButton.icon(
            onPressed: _loading ? null : _startQrFlow,
            icon: const Icon(Icons.refresh, size: 18),
            label: const Text('刷新二维码'),
          ),
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: const Text('取消'),
        ),
        if (_modeIndex == 1)
          FilledButton(
            onPressed: _loading ? null : _submitTokens,
            child: _loading
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Text('验证并连接'),
          ),
      ],
    );
  }
}
