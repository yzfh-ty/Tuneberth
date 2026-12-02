import 'dart:async';

import 'package:flutter/foundation.dart';

import '../network/open115_client.dart';
import '../network/open115_config.dart';
import '../network/open115_exception.dart';
import '../network/open115_models.dart';
import 'auth_tokens.dart';
import 'cloud115_user.dart';
import 'token_store.dart';

enum AuthStatus { disconnected, restoring, authorizing, connected, error }

/// Coordinates 115 OpenAPI authentication, credential persistence, and
/// single-flight token refresh.
class AuthSession extends ChangeNotifier {
  AuthSession({
    required this._tokenStore,
    required this._client,
    String appId = Open115Config.defaultAppId,
  }) : _appId = appId.trim().isEmpty ? Open115Config.defaultAppId : appId;

  final TokenStore _tokenStore;
  final Open115Client _client;

  AuthStatus _status = AuthStatus.disconnected;
  AuthTokens? _tokens;
  Cloud115User? _user;
  String _appId;
  String? _errorMessage;
  int _sessionEpoch = 0;
  Future<AuthTokens>? _inflightRefresh;

  AuthStatus get status => _status;
  Cloud115User? get user => _user;
  String get appId => _appId;
  String? get errorMessage => _errorMessage;
  int get sessionEpoch => _sessionEpoch;
  bool get isConnected =>
      _status == AuthStatus.connected && (_tokens?.hasAnyToken ?? false);
  bool get hasCredentials => _tokens?.hasAnyToken ?? false;

  void setAppId(String value) {
    final trimmed = value.trim();
    final next = trimmed.isEmpty ? Open115Config.defaultAppId : trimmed;
    if (next == _appId) return;
    _appId = next;
    notifyListeners();
  }

  /// Restores saved credentials at startup without wiping them on transient
  /// network failures.
  Future<void> restore() async {
    final epoch = _sessionEpoch;
    _status = AuthStatus.restoring;
    _errorMessage = null;
    notifyListeners();

    try {
      final stored = await _tokenStore.read();
      if (epoch != _sessionEpoch) return;
      if (stored == null || !stored.hasAnyToken) {
        _tokens = null;
        _user = null;
        _status = AuthStatus.disconnected;
        notifyListeners();
        return;
      }

      _tokens = stored;
      if (!stored.hasAccessToken || stored.isExpiringSoon()) {
        if (stored.hasRefreshToken) {
          await refreshTokens();
        }
      }
      if (epoch != _sessionEpoch) return;

      final profile = await runAuthenticated(_client.getUserInfo);
      if (epoch != _sessionEpoch) return;

      _user = profile;
      _status = AuthStatus.connected;
      _errorMessage = null;
      notifyListeners();
    } on Open115Exception catch (error) {
      if (epoch != _sessionEpoch) return;
      _status = AuthStatus.error;
      _errorMessage = error.isAuthCode ? '115 授权已失效，请重新扫码或导入令牌' : error.message;
      notifyListeners();
    } catch (error) {
      if (epoch != _sessionEpoch) return;
      _status = AuthStatus.error;
      _errorMessage = '恢复 115 会话失败：$error';
      notifyListeners();
    }
  }

  /// Starts a PKCE QR code device authorization session.
  Future<Open115DeviceCode> startQrAuth({String? appIdOverride}) async {
    final targetAppId = (appIdOverride ?? _appId).trim();
    final effectiveAppId = targetAppId.isEmpty
        ? Open115Config.defaultAppId
        : targetAppId;
    _status = AuthStatus.authorizing;
    _errorMessage = null;
    notifyListeners();

    try {
      return await _client.authDeviceCode(clientId: effectiveAppId);
    } catch (error) {
      _status = isConnected ? AuthStatus.connected : AuthStatus.error;
      _errorMessage = error is Open115Exception
          ? error.message
          : '获取 115 授权二维码失败：$error';
      notifyListeners();
      rethrow;
    }
  }

  Future<Open115QrStatus> pollQrStatus(Open115DeviceCode deviceCode) {
    return _client.qrCodeStatus(
      uid: deviceCode.uid,
      time: deviceCode.time,
      sign: deviceCode.sign,
    );
  }

  /// Exchanges a confirmed device code for OAuth tokens and fetches profile.
  Future<Cloud115User> completeQrAuth(Open115DeviceCode deviceCode) async {
    final epoch = ++_sessionEpoch;
    try {
      final tokens = await _client.deviceCodeToToken(
        uid: deviceCode.uid,
        codeVerifier: deviceCode.codeVerifier,
      );
      if (epoch != _sessionEpoch) {
        throw const Open115Exception(
          kind: Open115ErrorKind.cancelled,
          message: '授权会话已取消',
        );
      }
      await _persistTokens(tokens);
      final user = await _client.getUserInfo(tokens.accessToken);
      if (epoch != _sessionEpoch) {
        throw const Open115Exception(
          kind: Open115ErrorKind.cancelled,
          message: '授权会话已取消',
        );
      }
      _user = user;
      _status = AuthStatus.connected;
      _errorMessage = null;
      notifyListeners();
      return user;
    } catch (error) {
      if (epoch == _sessionEpoch) {
        _status = AuthStatus.error;
        _errorMessage = error is Open115Exception
            ? error.message
            : '换取 115 令牌失败：$error';
        notifyListeners();
      }
      rethrow;
    }
  }

  /// Connects using an existing `refresh_token` and optional `access_token`
  /// (compatible with tokens obtained from OpenList / `api.oplist.org`).
  Future<Cloud115User> signInWithTokens({
    String accessToken = '',
    required String refreshToken,
  }) async {
    final cleanAccess = accessToken.trim();
    final cleanRefresh = refreshToken.trim();
    if (cleanAccess.isEmpty && cleanRefresh.isEmpty) {
      throw const Open115Exception(
        kind: Open115ErrorKind.authExpired,
        message: '请至少填写 Refresh Token 或 Access Token',
      );
    }

    final epoch = ++_sessionEpoch;
    _status = AuthStatus.authorizing;
    _errorMessage = null;
    notifyListeners();

    try {
      var candidate = AuthTokens(
        accessToken: cleanAccess,
        refreshToken: cleanRefresh,
      );
      _tokens = candidate;

      if (!candidate.hasAccessToken) {
        candidate = await refreshTokens();
      } else {
        await _persistTokens(candidate);
      }
      if (epoch != _sessionEpoch) {
        throw const Open115Exception(
          kind: Open115ErrorKind.cancelled,
          message: '连接已取消',
        );
      }

      final profile = await runAuthenticated(_client.getUserInfo);
      if (epoch != _sessionEpoch) {
        throw const Open115Exception(
          kind: Open115ErrorKind.cancelled,
          message: '连接已取消',
        );
      }

      _user = profile;
      _status = AuthStatus.connected;
      _errorMessage = null;
      notifyListeners();
      return profile;
    } catch (error) {
      if (epoch == _sessionEpoch) {
        _status = AuthStatus.error;
        _errorMessage = error is Open115Exception
            ? error.message
            : '连接 115 失败：$error';
        notifyListeners();
      }
      rethrow;
    }
  }

  void cancelAuthorizing() {
    if (_status == AuthStatus.authorizing) {
      _status = _user != null && hasCredentials
          ? AuthStatus.connected
          : AuthStatus.disconnected;
      notifyListeners();
    }
  }

  /// Executes [action] with a valid access token and retries once after a
  /// single-flight refresh if 115 reports an expired token (`99` / `401*`).
  Future<T> runAuthenticated<T>(
    Future<T> Function(String accessToken) action,
  ) async {
    final epoch = _sessionEpoch;
    var tokens = _tokens;
    if (tokens == null || !tokens.hasAnyToken) {
      throw const Open115Exception(
        kind: Open115ErrorKind.authExpired,
        message: '尚未连接 115 账号',
      );
    }

    if (!tokens.hasAccessToken || tokens.isExpiringSoon()) {
      if (tokens.hasRefreshToken) {
        tokens = await refreshTokens();
      }
    }

    try {
      return await action(tokens.accessToken);
    } on Open115Exception catch (error) {
      if (!error.isAuthCode || !(_tokens?.hasRefreshToken ?? false)) {
        rethrow;
      }
      if (epoch != _sessionEpoch) {
        throw const Open115Exception(
          kind: Open115ErrorKind.cancelled,
          message: '账号状态已变更',
        );
      }
      final refreshed = await refreshTokens();
      if (epoch != _sessionEpoch) {
        throw const Open115Exception(
          kind: Open115ErrorKind.cancelled,
          message: '账号状态已变更',
        );
      }
      return await action(refreshed.accessToken);
    }
  }

  /// Refreshes tokens once across concurrent callers and preserves rotated
  /// refresh tokens atomically.
  Future<AuthTokens> refreshTokens() {
    final existing = _inflightRefresh;
    if (existing != null) return existing;

    final future = _performRefresh();
    _inflightRefresh = future;
    future.whenComplete(() {
      if (identical(_inflightRefresh, future)) {
        _inflightRefresh = null;
      }
    });
    return future;
  }

  Future<AuthTokens> _performRefresh() async {
    final epoch = _sessionEpoch;
    final current = _tokens;
    if (current == null || !current.hasRefreshToken) {
      throw const Open115Exception(
        kind: Open115ErrorKind.authExpired,
        message: '缺少 Refresh Token，请重新授权',
      );
    }

    final refreshed = await _client.refreshToken(current.refreshToken);
    if (epoch != _sessionEpoch) {
      throw const Open115Exception(
        kind: Open115ErrorKind.cancelled,
        message: '账号已断开连接',
      );
    }

    // Preserve previous usable refresh/access token if server omits a field.
    final merged = AuthTokens(
      accessToken: refreshed.hasAccessToken
          ? refreshed.accessToken
          : current.accessToken,
      refreshToken: refreshed.hasRefreshToken
          ? refreshed.refreshToken
          : current.refreshToken,
      expiresAt: refreshed.expiresAt ?? current.expiresAt,
    );

    await _persistTokens(merged);
    return merged;
  }

  Future<void> _persistTokens(AuthTokens tokens) async {
    _tokens = tokens;
    await _tokenStore.write(tokens);
  }

  Future<void> disconnect() async {
    _sessionEpoch++;
    _inflightRefresh = null;
    _tokens = null;
    _user = null;
    _errorMessage = null;
    _status = AuthStatus.disconnected;
    await _tokenStore.clear();
    notifyListeners();
  }
}
