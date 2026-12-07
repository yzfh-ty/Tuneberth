import 'dart:async';

import 'package:flutter/foundation.dart';

import '../network/open115_client.dart';
import '../network/open115_config.dart';
import '../network/open115_exception.dart';
import '../network/open115_models.dart';
import 'auth_tokens.dart';
import 'cloud115_account.dart';
import 'cloud115_user.dart';
import 'token_store.dart';

export 'cloud115_account.dart' show AuthStatus;

/// Coordinates 115 OpenAPI authentication, credential persistence, and
/// single-flight token refresh.
class AuthSession extends ChangeNotifier implements Cloud115Account {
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
  int? _authorizationGeneration;
  Future<AuthTokens>? _inflightRefresh;
  Future<void> _persistence = Future.value();
  final _acceptedOperations = <Future<void>>{};
  Future<void>? _retirementDrain;
  (Object, StackTrace)? _unconfirmedStoreFailure;
  int? _replacementEpoch;
  Future<void>? _disconnecting;
  int? _disconnectingEpoch;
  bool _disconnectPending = false;
  bool _disposed = false;

  @override
  AuthStatus get status => _status;
  @override
  Cloud115User? get user => _user;
  @override
  String get appId => _appId;
  @override
  String? get errorMessage => _errorMessage;
  @override
  int get sessionEpoch => _sessionEpoch;
  @override
  int? get authorizationGeneration => _authorizationGeneration;
  @override
  bool get isConnected =>
      _status == AuthStatus.connected && (_tokens?.hasAnyToken ?? false);
  @override
  bool get hasCredentials => _tokens?.hasAnyToken ?? false;

  /// The current process has revoked account access, but persistent credential
  /// removal has not yet been acknowledged. Restore must not resurrect them.
  @override
  bool get disconnectPending => _disconnectPending;
  @override
  bool get isDisconnecting => _disconnecting != null;

  static const _disconnectFailureMessage = '未能确认已清除 115 凭据，请重试断开。当前会话已停止使用此账号。';

  bool _isCurrent(int epoch) => !_disposed && epoch == _sessionEpoch;

  void _checkCurrent(int epoch) {
    if (!_isCurrent(epoch)) {
      throw const Open115Exception(
        kind: Open115ErrorKind.cancelled,
        message: '账号状态已变更',
      );
    }
  }

  int _beginSession() {
    _checkCurrent(_sessionEpoch);
    _inflightRefresh = null;
    _authorizationGeneration = null;
    return ++_sessionEpoch;
  }

  int? _storedAuthorizationGeneration() {
    final store = _tokenStore;
    return store is AuthorizationTokenStore
        ? store.authorizationGeneration
        : null;
  }

  bool _sameTokens(AuthTokens? left, AuthTokens right) =>
      left != null &&
      left.accessToken == right.accessToken &&
      left.refreshToken == right.refreshToken &&
      (left.expiresAt == null
          ? right.expiresAt == null
          : right.expiresAt != null &&
                left.expiresAt!.isAtSameMomentAs(right.expiresAt!));

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  Future<T> _serializePersistence<T>(Future<T> Function() action) {
    final operation = _trackOperation(() => _persistence.then((_) => action()));
    // Keep a failed caller's commit from poisoning later clear/sign-in work.
    _persistence = operation.then<void>((_) {}, onError: (Object _) {});
    return operation;
  }

  Future<T> _trackOperation<T>(Future<T> Function() action) {
    final completion = Completer<void>();
    _acceptedOperations.add(completion.future);
    void release() {
      _acceptedOperations.remove(completion.future);
      completion.complete();
    }

    try {
      final operation = action();
      unawaited(
        operation.then<void>(
          (_) => release(),
          onError: (Object _, StackTrace _) => release(),
        ),
      );
      return operation;
    } catch (error, stack) {
      release();
      return Future.error(error, stack);
    }
  }

  Future<T> _observeStore<T>(Future<T> Function() action) async {
    try {
      final result = await action();
      _unconfirmedStoreFailure = null;
      return result;
    } catch (error, stack) {
      _unconfirmedStoreFailure = (error, stack);
      rethrow;
    }
  }

  /// Composition calls this after source/download consumers have drained.
  /// Waits the real cold restore, authenticated requests, refreshes, disconnect
  /// and persistence callbacks without revoking credentials or replaying I/O.
  /// Raw execution remains available to already accepted source continuations;
  /// graph-facing admission is closed separately by AppAccountCommands.
  Future<void> drainForRetirement() {
    final existing = _retirementDrain;
    if (existing != null) return existing;
    final completion = Completer<void>();
    _retirementDrain = completion.future;
    unawaited(() async {
      try {
        while (true) {
          final persistence = _persistence;
          final refresh = _inflightRefresh;
          final disconnecting = _disconnecting;
          await Future.wait<void>([
            ..._acceptedOperations,
            persistence,
            if (refresh != null)
              refresh.then<void>((_) {}, onError: (Object _, StackTrace _) {}),
            if (disconnecting != null)
              disconnecting.then<void>(
                (_) {},
                onError: (Object _, StackTrace _) {},
              ),
          ]);
          if (_acceptedOperations.isEmpty &&
              identical(persistence, _persistence) &&
              identical(refresh, _inflightRefresh) &&
              identical(disconnecting, _disconnecting)) {
            final failure = _unconfirmedStoreFailure;
            if (failure != null) {
              Error.throwWithStackTrace(failure.$1, failure.$2);
            }
            break;
          }
        }
        completion.complete();
      } catch (error, stack) {
        completion.completeError(error, stack);
      } finally {
        if (identical(_retirementDrain, completion.future)) {
          _retirementDrain = null;
        }
      }
    }());
    return completion.future;
  }

  @override
  void setAppId(String value) {
    final trimmed = value.trim();
    final next = trimmed.isEmpty ? Open115Config.defaultAppId : trimmed;
    if (next == _appId) return;
    _appId = next;
    _notify();
  }

  /// Restores saved credentials at startup without wiping them on transient
  /// network failures.
  @override
  Future<void> restore() => _trackOperation(_restore);

  Future<void> _restore() async {
    var epoch = _sessionEpoch;
    _checkCurrent(epoch);
    // An explicit sign-in owns this epoch until its profile work finishes.
    // Visible authorization can be cancelled without ending that operation.
    if (_status == AuthStatus.authorizing || _replacementEpoch == epoch) return;
    if (_disconnectPending) {
      // A requested sign-out takes precedence over restoring disk contents.
      final clearing = _disconnectingEpoch == epoch ? _disconnecting : null;
      if (clearing != null) {
        try {
          await clearing;
        } catch (_) {
          // disconnect retains the explicit retry state and its safe message.
        }
      }
      // A failed clear requires a fresh explicit user intent. Automatically
      // observing a newer store revision here could sign out another owner.
      return;
    }
    _status = AuthStatus.restoring;
    _errorMessage = null;
    _notify();

    try {
      final observation = await _serializePersistence(() async {
        _checkCurrent(epoch);
        final stored = await _observeStore(_tokenStore.read);
        return (stored, _storedAuthorizationGeneration());
      });
      if (!_isCurrent(epoch)) return;
      final (stored, generation) = observation;
      final authorizationChanged =
          _authorizationGeneration != null &&
          generation != _authorizationGeneration;
      if (authorizationChanged) {
        // A restored replacement retires old in-process HTTP results too.
        // Ordinary token refresh retains this generation and its valid work.
        epoch = _beginSession();
        _tokens = null;
        _user = null;
      }
      _authorizationGeneration = generation;
      _tokens = stored;
      if (authorizationChanged) {
        // Listeners must revoke old sources as soon as the durable replacement
        // is observed, even if fetching the new profile is slow or offline.
        _notify();
        if (!_isCurrent(epoch)) return;
      }
      if (stored == null || !stored.hasAnyToken) {
        _tokens = null;
        _user = null;
        _status = AuthStatus.disconnected;
        _notify();
        return;
      }

      if (!stored.hasAccessToken || stored.isExpiringSoon()) {
        if (stored.hasRefreshToken) {
          await refreshTokens();
        }
      }
      if (!_isCurrent(epoch)) return;

      final profile = await runAuthenticated(_client.getUserInfo);
      if (!_isCurrent(epoch)) return;

      _user = profile;
      _status = AuthStatus.connected;
      _errorMessage = null;
      _notify();
    } on TokenStoreException catch (error) {
      _revokeForStoreFailure(error, epoch);
    } on Open115Exception catch (error) {
      if (!_isCurrent(epoch)) return;
      _status = AuthStatus.error;
      _errorMessage = error.isAuthCode ? '115 授权已失效，请重新扫码或导入令牌' : error.message;
      _notify();
    } catch (error) {
      if (!_isCurrent(epoch)) return;
      _status = AuthStatus.error;
      _errorMessage = '恢复 115 会话失败：$error';
      _notify();
    }
  }

  /// Starts a PKCE QR code device authorization session.
  @override
  Future<Open115DeviceCode> startQrAuth({String? appIdOverride}) =>
      _trackOperation(() => _startQrAuth(appIdOverride: appIdOverride));

  Future<Open115DeviceCode> _startQrAuth({String? appIdOverride}) async {
    final epoch = _sessionEpoch;
    _checkCurrent(epoch);
    final targetAppId = (appIdOverride ?? _appId).trim();
    final effectiveAppId = targetAppId.isEmpty
        ? Open115Config.defaultAppId
        : targetAppId;
    _status = AuthStatus.authorizing;
    _errorMessage = null;
    _notify();

    try {
      _checkCurrent(epoch);
      final code = await _client.authDeviceCode(clientId: effectiveAppId);
      _checkCurrent(epoch);
      return code;
    } catch (error) {
      if (_isCurrent(epoch)) {
        _status = isConnected ? AuthStatus.connected : AuthStatus.error;
        _errorMessage = error is Open115Exception
            ? error.message
            : '获取 115 授权二维码失败：$error';
        _notify();
      }
      rethrow;
    }
  }

  @override
  Future<Open115QrStatus> pollQrStatus(Open115DeviceCode deviceCode) =>
      _trackOperation(
        () => _client.qrCodeStatus(
          uid: deviceCode.uid,
          time: deviceCode.time,
          sign: deviceCode.sign,
        ),
      );

  /// Exchanges a confirmed device code for OAuth tokens and fetches profile.
  @override
  Future<Cloud115User> completeQrAuth(Open115DeviceCode deviceCode) =>
      _trackOperation(() => _completeQrAuth(deviceCode));

  Future<Cloud115User> _completeQrAuth(Open115DeviceCode deviceCode) async {
    final epoch = _beginSession();
    _replacementEpoch = epoch;
    _tokens = null;
    _user = null;
    _status = AuthStatus.authorizing;
    _errorMessage = null;
    _notify();
    var credentialsCommitted = false;
    try {
      await _prepareReplacement(epoch);
      final tokens = await _client.deviceCodeToToken(
        uid: deviceCode.uid,
        codeVerifier: deviceCode.codeVerifier,
      );
      if (!_isCurrent(epoch)) {
        throw const Open115Exception(
          kind: Open115ErrorKind.cancelled,
          message: '授权会话已取消',
        );
      }
      await _persistTokens(tokens, epoch);
      credentialsCommitted = true;
      _checkCurrent(epoch);
      final user = await _client.getUserInfo(tokens.accessToken);
      if (!_isCurrent(epoch)) {
        throw const Open115Exception(
          kind: Open115ErrorKind.cancelled,
          message: '授权会话已取消',
        );
      }
      _user = user;
      _status = AuthStatus.connected;
      _errorMessage = null;
      _notify();
      _checkCurrent(epoch);
      return user;
    } catch (error) {
      if (_isCurrent(epoch)) {
        if (!credentialsCommitted) {
          _tokens = null;
          _user = null;
        }
        _status = AuthStatus.error;
        _errorMessage = error is Open115Exception
            ? error.message
            : '换取 115 令牌失败：$error';
        _notify();
      }
      rethrow;
    } finally {
      if (_replacementEpoch == epoch) _replacementEpoch = null;
    }
  }

  /// Connects using an existing `refresh_token` and optional `access_token`
  /// (compatible with tokens obtained from OpenList / `api.oplist.org`).
  @override
  Future<Cloud115User> signInWithTokens({
    String accessToken = '',
    required String refreshToken,
  }) => _trackOperation(
    () =>
        _signInWithTokens(accessToken: accessToken, refreshToken: refreshToken),
  );

  Future<Cloud115User> _signInWithTokens({
    required String accessToken,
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

    final epoch = _beginSession();
    _replacementEpoch = epoch;
    _tokens = null;
    _user = null;
    _status = AuthStatus.authorizing;
    _errorMessage = null;
    _notify();

    var credentialsCommitted = false;
    try {
      // Clear is already queued before its notification. A later explicit
      // replacement waits for it, but a failed old clear cannot poison this
      // new write: the serialization tail deliberately absorbs prior errors.
      await _prepareReplacement(epoch);
      var candidate = AuthTokens(
        accessToken: cleanAccess,
        refreshToken: cleanRefresh,
      );

      if (!candidate.hasAccessToken) {
        // This candidate has no usable access token. Concurrent authenticated
        // calls must join the single refresh, including its durable write ACK.
        _tokens = candidate;
        candidate = await refreshTokens();
      } else {
        await _persistTokens(candidate, epoch);
      }
      credentialsCommitted = true;
      if (!_isCurrent(epoch)) {
        throw const Open115Exception(
          kind: Open115ErrorKind.cancelled,
          message: '连接已取消',
        );
      }

      final profile = await runAuthenticated(_client.getUserInfo);
      if (!_isCurrent(epoch)) {
        throw const Open115Exception(
          kind: Open115ErrorKind.cancelled,
          message: '连接已取消',
        );
      }

      _user = profile;
      _status = AuthStatus.connected;
      _errorMessage = null;
      _notify();
      _checkCurrent(epoch);
      return profile;
    } catch (error) {
      if (_isCurrent(epoch)) {
        if (!credentialsCommitted) {
          _tokens = null;
          _user = null;
        }
        _status = AuthStatus.error;
        _errorMessage = error is Open115Exception
            ? error.message
            : '连接 115 失败：$error';
        _notify();
      }
      rethrow;
    } finally {
      if (_replacementEpoch == epoch) _replacementEpoch = null;
    }
  }

  @override
  void cancelAuthorizing() {
    if (_status == AuthStatus.authorizing) {
      _status = _user != null && hasCredentials
          ? AuthStatus.connected
          : AuthStatus.disconnected;
      _notify();
    }
  }

  /// Executes [action] with a valid access token and retries once after a
  /// single-flight refresh if 115 reports an expired token (`99` / `401*`).
  Future<T> runAuthenticated<T>(
    Future<T> Function(String accessToken) action,
  ) => _trackOperation(() => _runAuthenticated(action));

  Future<T> _runAuthenticated<T>(
    Future<T> Function(String accessToken) action,
  ) async {
    final epoch = _sessionEpoch;
    _checkCurrent(epoch);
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
      _checkCurrent(epoch);
      final result = await action(tokens.accessToken);
      _checkCurrent(epoch);
      return result;
    } on Open115Exception catch (error) {
      _checkCurrent(epoch);
      if (!error.isAuthCode || !(_tokens?.hasRefreshToken ?? false)) {
        rethrow;
      }
      final refreshed = await refreshTokens();
      _checkCurrent(epoch);
      final result = await action(refreshed.accessToken);
      _checkCurrent(epoch);
      return result;
    }
  }

  /// Refreshes tokens once across concurrent callers and preserves rotated
  /// refresh tokens atomically.
  Future<AuthTokens> refreshTokens() {
    if (_disposed) {
      return Future.error(
        const Open115Exception(
          kind: Open115ErrorKind.cancelled,
          message: '账号状态已变更',
        ),
      );
    }
    final existing = _inflightRefresh;
    if (existing != null) return existing;

    final completion = Completer<AuthTokens>();
    final future = completion.future;
    _inflightRefresh = future;
    void release() {
      if (identical(_inflightRefresh, future)) {
        _inflightRefresh = null;
      }
    }

    // whenComplete would create an unobserved error Future on refresh failure.
    unawaited(
      future.then<void>((_) => release(), onError: (Object _) => release()),
    );
    unawaited(
      _trackOperation(_performRefresh)
          .then(completion.complete, onError: completion.completeError),
    );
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
    if (!_isCurrent(epoch)) {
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

    final committed = await _persistTokens(
      merged,
      epoch,
      expectedTokens: current,
    );
    _checkCurrent(epoch);
    return committed;
  }

  Future<AuthTokens> _persistTokens(
    AuthTokens tokens,
    int epoch, {
    AuthTokens? expectedTokens,
  }) => _serializePersistence(() async {
    _checkCurrent(epoch);
    if (expectedTokens != null && !_sameTokens(_tokens, expectedTokens)) {
      // Restore may observe a newer durable token rotation without changing
      // authorization. Its new CAS observation cannot authorize this older
      // refresh response to overwrite the newer acknowledged credentials.
      final current = _tokens;
      if (current == null || !current.hasAnyToken) {
        throw const Open115Exception(
          kind: Open115ErrorKind.cancelled,
          message: '账号状态已变更',
        );
      }
      return current;
    }
    try {
      await _observeStore(() => _tokenStore.write(tokens));
    } on TokenStoreException catch (error) {
      _revokeForStoreFailure(error, epoch);
      rethrow;
    }
    _checkCurrent(epoch);
    _tokens = tokens;
    _authorizationGeneration = _storedAuthorizationGeneration();
    _disconnectPending = false;
    return tokens;
  });

  Future<void> _prepareReplacement(int epoch) =>
      _serializePersistence(() async {
        _checkCurrent(epoch);
        final store = _tokenStore;
        try {
          if (store is TokenStoreReplacementObserver) {
            await _observeStore(
              (store as TokenStoreReplacementObserver).observeForReplacement,
            );
          }
          _checkCurrent(epoch);
          if (store is AuthorizationTokenStore) {
            await _observeStore(store.beginReplacement);
            _checkCurrent(epoch);
            _authorizationGeneration = store.authorizationGeneration;
            _disconnectPending = false;
            _notify();
          }
        } on TokenStoreException catch (error) {
          _revokeForStoreFailure(error, epoch);
          rethrow;
        }
        _checkCurrent(epoch);
      });

  void _revokeForStoreFailure(TokenStoreException error, int epoch) {
    if (!_isCurrent(epoch)) return;
    _sessionEpoch++;
    _authorizationGeneration = null;
    _inflightRefresh = null;
    _tokens = null;
    _user = null;
    _status = AuthStatus.error;
    _errorMessage = error.message;
    _notify();
  }

  @override
  Future<void> disconnect() => _trackOperation(_disconnect);

  Future<void> _disconnect() {
    final existing = _disconnecting;
    if (existing != null && _disconnectingEpoch == _sessionEpoch) {
      return existing;
    }
    final epoch = _beginSession();
    _tokens = null;
    _user = null;
    _errorMessage = null;
    _status = AuthStatus.disconnected;
    _disconnectPending = true;
    // Queue before notifying: a listener may synchronously begin a new sign-in.
    // Clear must drain older writes, and later sign-ins must commit after it.
    final clearing = _serializePersistence(() async {
      final store = _tokenStore;
      if (store is TokenStoreReplacementObserver) {
        await _observeStore(
          (store as TokenStoreReplacementObserver).observeForReplacement,
        );
      }
      // This accepted clear must still drain after a later explicit sign-in
      // changes the in-memory epoch. Its replacement write is queued after it.
      await _observeStore(store.clear);
      return _storedAuthorizationGeneration();
    });
    final operation = clearing.then<void>(
      (generation) {
        if (!_isCurrent(epoch)) return;
        _authorizationGeneration = generation;
        _disconnectPending = false;
        _errorMessage = null;
        _status = AuthStatus.disconnected;
      },
      onError: (Object error, StackTrace stackTrace) {
        if (_isCurrent(epoch)) {
          _disconnectPending = true;
          _status = AuthStatus.error;
          _errorMessage = _disconnectFailureMessage;
        }
        Error.throwWithStackTrace(error, stackTrace);
      },
    );
    _disconnecting = operation;
    _disconnectingEpoch = epoch;
    void release() {
      if (identical(_disconnecting, operation)) {
        _disconnecting = null;
        _disconnectingEpoch = null;
        _notify();
      }
    }

    unawaited(
      operation.then<void>((_) => release(), onError: (Object _) => release()),
    );
    _notify();
    return operation;
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _sessionEpoch++;
    _authorizationGeneration = null;
    _inflightRefresh = null;
    super.dispose();
  }
}
