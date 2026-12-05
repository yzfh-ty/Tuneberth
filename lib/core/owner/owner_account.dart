import 'dart:async';

import 'package:flutter/foundation.dart';

import '../auth/cloud115_account.dart';
import '../auth/cloud115_user.dart';
import '../network/open115_config.dart';
import '../network/open115_models.dart';
import 'owner_rpc.dart';

const _accountFailure = '115 账号操作未能确认，请重试。';
const _disconnectFailure = '尚未确认清除登录信息，请重试断开。';
const _appIdFailure = '115 AppID 尚未确认保存，请重试。';
const _maximumInteger = 9007199254740991;

/// The UI observes safe state and submits commands to one account owner. It
/// never owns a token store, refresh loop, HTTP client or owner lifetime.
final class OwnerAccountFacade extends ChangeNotifier
    implements Cloud115Account {
  OwnerAccountFacade({
    required OwnerRpc rpc,
    String initialAppId = Open115Config.defaultAppId,
  }) : _rpc = rpc,
       _bootId = rpc.bootId,
       _state = _AccountState.empty(_normalizeAppId(initialAppId)) {
    _subscription = rpc.events.listen(
      _onEvent,
      onError: (Object _) => _connectionLost(),
      onDone: _connectionLost,
    );
  }

  final OwnerRpc _rpc;
  late final StreamSubscription<OwnerRpcEvent> _subscription;
  String _bootId;
  _AccountState _state;
  int _revision = -1;
  int _epoch = 0;
  int _intent = 0;
  bool _disposed = false;
  bool _fenced = false;
  bool _localDisconnectPending = false;
  bool _localDisconnecting = false;
  bool _cancelledAuthorizing = false;
  AuthStatus _fencedStatus = AuthStatus.disconnected;
  String? _localError;
  String? _candidateAppId;

  Future<void> initialize() async {
    await _request('account.snapshot', const {}, releaseFence: true);
  }

  @override
  AuthStatus get status {
    if (_disposed || _rpc.isClosed) return AuthStatus.error;
    if (_fenced) return _fencedStatus;
    if (_cancelledAuthorizing && _state.status == AuthStatus.authorizing) {
      return _state.user != null && _state.hasCredentials
          ? AuthStatus.connected
          : AuthStatus.disconnected;
    }
    return _state.status;
  }

  @override
  Cloud115User? get user =>
      _disposed || _fenced || _rpc.isClosed ? null : _state.user;
  @override
  String get appId => _candidateAppId ?? _state.appId;
  @override
  String? get errorMessage =>
      _localError ?? (_rpc.isClosed ? _accountFailure : _state.errorMessage);
  @override
  int get sessionEpoch => _epoch;
  @override
  int? get authorizationGeneration => _disposed || _fenced || _rpc.isClosed
      ? null
      : _state.authorizationGeneration;
  @override
  bool get isConnected =>
      !_disposed && !_fenced && !_rpc.isClosed && _state.isConnected;
  @override
  bool get hasCredentials =>
      !_disposed && !_fenced && !_rpc.isClosed && _state.hasCredentials;
  @override
  bool get disconnectPending =>
      _localDisconnectPending || _state.disconnectPending;
  @override
  bool get isDisconnecting =>
      _localDisconnecting || (!_fenced && _state.isDisconnecting);

  bool get appIdConfirmed => _candidateAppId == null && _state.appIdConfirmed;

  @override
  void setAppId(String value) {
    _checkOpen();
    final normalized = _normalizeAppId(value);
    if (normalized == appId && appIdConfirmed) return;
    _candidateAppId = normalized;
    _localError = null;
    _notify();
    try {
      _rpc.directive('account.setAppId', {'value': normalized});
    } catch (_) {
      _localError = _appIdFailure;
      _notify();
      rethrow;
    }
  }

  /// Composition awaits the durable owner ACK before reporting settings saved.
  /// The directive and confirmation are idempotent for the same candidate.
  Future<void> saveAppId(String value) async {
    final target = _normalizeAppId(value);
    setAppId(value);
    try {
      await _request('account.setAppId', {'value': appId});
      if (!appIdConfirmed || appId != target) {
        throw const OwnerUnavailableException();
      }
    } catch (_) {
      if (!_disposed && appId == target) {
        _localError = _appIdFailure;
        _notify();
      }
      rethrow;
    }
  }

  @override
  Future<void> restore() async {
    // A lost revoke ACK requires an explicit retry, not automatic restoration.
    if (_localDisconnectPending) return;
    await _request('account.restore', const {}, releaseFence: true);
  }

  @override
  Future<Open115DeviceCode> startQrAuth({String? appIdOverride}) async {
    _checkOpen();
    _cancelledAuthorizing = false;
    final reply = await _request('account.startQr', {'appId': ?appIdOverride});
    final value = _map(reply['value']);
    _fields(value, const {'uid', 'time', 'qrCodeContent'});
    return Open115DeviceCode(
      uid: _string(value, 'uid', 256),
      time: _integer(value, 'time'),
      qrCodeContent: _string(value, 'qrCodeContent', 16384),
      // The real PKCE challenge stays with the owner which created it.
      sign: '',
      codeVerifier: '',
    );
  }

  @override
  Future<Open115QrStatus> pollQrStatus(Open115DeviceCode deviceCode) async {
    final reply = await _request('account.pollQr', {'uid': deviceCode.uid});
    final value = _map(reply['value']);
    _fields(value, const {'statusCode', 'kind'});
    final kindName = _string(value, 'kind', 32);
    final kind = Open115QrStatusKind.values
        .where((item) => item.name == kindName)
        .firstOrNull;
    final code = value['statusCode'];
    if (kind == null || code is! int || code < -2 || code > 1000) {
      throw const OwnerProtocolException();
    }
    return Open115QrStatus(statusCode: code, kind: kind);
  }

  @override
  Future<Cloud115User> completeQrAuth(Open115DeviceCode deviceCode) {
    _beginReplacement();
    return _replace('account.completeQr', {'uid': deviceCode.uid});
  }

  @override
  Future<Cloud115User> signInWithTokens({
    String accessToken = '',
    required String refreshToken,
  }) {
    _beginReplacement();
    return _replace('account.signIn', {
      'accessToken': accessToken,
      'refreshToken': refreshToken,
    });
  }

  Future<Cloud115User> _replace(
    String operation,
    Map<String, Object?> payload,
  ) async {
    final reply = await _request(operation, payload, releaseFence: true);
    return _decodeUser(reply['value']);
  }

  void _beginReplacement() {
    _checkOpen();
    _intent++;
    _epoch++;
    _fenced = true;
    _fencedStatus = AuthStatus.authorizing;
    _localDisconnectPending = false;
    _localDisconnecting = false;
    _cancelledAuthorizing = false;
    _localError = null;
    _notify();
  }

  @override
  void cancelAuthorizing() {
    _checkOpen();
    _intent++;
    _cancelledAuthorizing = true;
    if (_fencedStatus == AuthStatus.authorizing) {
      _fencedStatus = AuthStatus.disconnected;
    }
    _notify();
    _rpc.directive('account.cancelAuthorizing', const {});
  }

  @override
  Future<void> disconnect() {
    _checkOpen();
    // This must happen before returning the Future. Account controls and
    // playback consumers read the epoch immediately after calling disconnect.
    _intent++;
    _epoch++;
    _fenced = true;
    _fencedStatus = AuthStatus.disconnected;
    _localDisconnectPending = true;
    _localDisconnecting = true;
    _localError = null;
    _notify();
    return _disconnect();
  }

  Future<void> _disconnect() async {
    final intent = _intent;
    try {
      final reply = await _request('account.disconnect', const {});
      final state = _AccountState.decode(reply['state']);
      if (state.hasCredentials ||
          state.isConnected ||
          state.disconnectPending ||
          state.isDisconnecting ||
          state.ownerEpoch != _state.ownerEpoch) {
        throw const OwnerProtocolException();
      }
      if (!_disposed && intent == _intent) {
        _localDisconnectPending = false;
        _localDisconnecting = false;
        _fenced = false;
        _localError = null;
        _notify();
      }
    } catch (_) {
      if (!_disposed && intent == _intent) {
        _localDisconnecting = false;
        _fencedStatus = AuthStatus.error;
        _localError = _disconnectFailure;
        _notify();
      }
      rethrow;
    }
  }

  Future<Map<String, Object?>> _request(
    String operation,
    Map<String, Object?> payload, {
    bool releaseFence = false,
  }) async {
    _checkOpen();
    final rpc = _rpc;
    try {
      if (rpc is OwnerRpcReady) await (rpc as OwnerRpcReady).ensureConnected();
      _checkOpen();
    } catch (_) {
      _connectionLost();
      rethrow;
    }
    _observeBoot();
    final intent = _intent;
    final boot = _bootId;
    try {
      final reply = await _rpc.call(operation, payload);
      _checkOpen();
      if (intent != _intent || boot != _rpc.bootId) {
        throw const OwnerUnavailableException();
      }
      _fields(reply, const {'state', 'value'});
      final state = _AccountState.decode(reply['state']);
      _accept(state);
      if (releaseFence && !_localDisconnectPending) {
        if (_state.ownerEpoch != state.ownerEpoch) {
          throw const OwnerUnavailableException();
        }
        _fenced = false;
        _localError = null;
        _notify();
      }
      return reply;
    } catch (_) {
      if (!_disposed && intent == _intent) {
        _localError = _localDisconnectPending
            ? _disconnectFailure
            : _accountFailure;
        if (_fenced) _fencedStatus = AuthStatus.error;
        _notify();
      }
      rethrow;
    }
  }

  void _onEvent(OwnerRpcEvent event) {
    if (_disposed) return;
    if (event.kind == 'closed' ||
        event.kind == 'disconnected' ||
        event.kind == 'unavailable') {
      _connectionLost();
      return;
    }
    if (event.kind != 'account') return;
    try {
      _observeBoot();
      _accept(_AccountState.decode(event.payload));
    } catch (_) {
      _connectionLost();
    }
  }

  void _observeBoot() {
    if (_bootId == _rpc.bootId) return;
    _bootId = _rpc.bootId;
    _revision = -1;
    _epoch++;
    _fenced = true;
    _fencedStatus = AuthStatus.error;
    _localError = _accountFailure;
  }

  void _accept(_AccountState state) {
    if (state.revision < _revision) return;
    if (_revision >= 0 && state.ownerEpoch < _state.ownerEpoch) {
      throw const OwnerProtocolException();
    }
    // Explicit replacement/revoke already advanced the UI epoch before its
    // Future was returned. Its owner ACK confirms that epoch instead of
    // advancing it again and invalidating the caller's cleanup guard.
    if (state.ownerEpoch != _state.ownerEpoch && !_fenced) _epoch++;
    _revision = state.revision;
    _state = state;
    if (_candidateAppId == state.appId && state.appIdConfirmed) {
      _candidateAppId = null;
      if (_localError == _appIdFailure) _localError = null;
    }
    if (state.status != AuthStatus.authorizing) {
      _cancelledAuthorizing = false;
    }
    _notify();
  }

  void _connectionLost() {
    if (_disposed) return;
    _intent++;
    _epoch++;
    _fenced = true;
    _fencedStatus = AuthStatus.error;
    _localDisconnecting = false;
    _localError = _localDisconnectPending
        ? _disconnectFailure
        : _accountFailure;
    _notify();
  }

  void _checkOpen() {
    if (_disposed || _rpc.isClosed) {
      throw const OwnerUnavailableException();
    }
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  Future<void> close() async {
    dispose();
    await _subscription.cancel();
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _intent++;
    unawaited(_subscription.cancel());
    super.dispose();
  }
}

/// Account-side RPC adapter. It receives every request without serializing a
/// long network operation ahead of a later logout. Only settings persistence
/// has a serialized barrier; an explicit revoke bypasses that barrier.
final class OwnerAccountHandler implements OwnerRpcHandler {
  OwnerAccountHandler({
    required Cloud115Account account,
    required this._saveAppId,
    required this._emitEvent,
  }) : _account = account,
       _lastOwnerEpoch = account.sessionEpoch,
       _confirmedAppId = account.appId {
    account.addListener(_changed);
  }

  final Cloud115Account _account;
  final Future<void> Function(String value) _saveAppId;
  final void Function(OwnerRpcEvent event) _emitEvent;
  final _challenges = <String, _Challenge>{};
  final _connections = <String, Object>{};
  int _revision = 0;
  int _lastOwnerEpoch;
  int _authorityIntent = 0;
  int _challengeGeneration = 0;
  int _settingGeneration = 0;
  String _confirmedAppId;
  String? _pendingAppId;
  bool _appIdFailed = false;
  Future<void> _settingsTail = Future.value();
  Future<void> _appIdBarrier = Future.value();
  bool _closed = false;

  static const _operations = {
    'account.snapshot',
    'account.restore',
    'account.startQr',
    'account.pollQr',
    'account.completeQr',
    'account.signIn',
    'account.disconnect',
    'account.cancelAuthorizing',
    'account.setAppId',
  };

  @override
  bool accepts(String operation) => _operations.contains(operation);

  @override
  Future<Map<String, Object?>> handle(
    String operation,
    Map<String, Object?> payload,
    OwnerCallContext context,
  ) {
    _checkOpen();
    if (!accepts(operation)) throw const OwnerProtocolException();
    if (!_connections.containsKey(context.connectionId)) {
      if (_connections.length >= 512) {
        throw const OwnerUnavailableException();
      }
      _connections[context.connectionId] = Object();
    }
    switch (operation) {
      case 'account.snapshot':
        _fields(payload, const {});
        return Future.value(_reply(null));
      case 'account.restore':
        _fields(payload, const {});
        final operation = _account.restore();
        final epoch = _account.sessionEpoch;
        return operation.then((_) => _reply(null, expectedEpoch: epoch));
      case 'account.startQr':
        _fields(payload, const {'appId'}, optional: const {'appId'});
        final appId = payload.containsKey('appId')
            ? _string(payload, 'appId', 256)
            : null;
        return _startQr(appId, context);
      case 'account.pollQr':
        _fields(payload, const {'uid'});
        return _pollQr(_challenge(_string(payload, 'uid', 256), context));
      case 'account.completeQr':
        _fields(payload, const {'uid'});
        final challenge = _challenge(_string(payload, 'uid', 256), context);
        _challenges.clear();
        final intent = ++_authorityIntent;
        return _authorize(
          intent,
          () => _account.completeQrAuth(challenge.code),
          context,
        );
      case 'account.signIn':
        _fields(payload, const {'accessToken', 'refreshToken'});
        final access = _string(payload, 'accessToken', 16384, allowEmpty: true);
        final refresh = _string(
          payload,
          'refreshToken',
          16384,
          allowEmpty: true,
        );
        _challenges.clear();
        _challengeGeneration++;
        final intent = ++_authorityIntent;
        return _authorize(
          intent,
          () => _account.signInWithTokens(
            accessToken: access,
            refreshToken: refresh,
          ),
          context,
        );
      case 'account.disconnect':
        _fields(payload, const {});
        _authorityIntent++;
        _challengeGeneration++;
        _challenges.clear();
        // Start before any await, even if an earlier settings write is held.
        final operation = _account.disconnect();
        final epoch = _account.sessionEpoch;
        return operation.then((_) => _reply(null, expectedEpoch: epoch));
      case 'account.cancelAuthorizing':
        _fields(payload, const {});
        _challengeGeneration++;
        _challenges.clear();
        _account.cancelAuthorizing();
        return Future.value(_reply(null));
      case 'account.setAppId':
        _fields(payload, const {'value'});
        return _setAppId(_normalizeAppId(_string(payload, 'value', 256)));
      default:
        throw const OwnerProtocolException();
    }
  }

  Future<Map<String, Object?>> _setAppId(String value) {
    if (_pendingAppId == value) {
      return _appIdBarrier.then((_) => _reply(null));
    }
    if (_pendingAppId == null && !_appIdFailed && value == _confirmedAppId) {
      return Future.value(_reply(null));
    }
    final generation = ++_settingGeneration;
    _pendingAppId = value;
    _appIdFailed = false;
    _account.setAppId(value);
    _changed();
    final saving = _settingsTail.then((_) async {
      _checkOpen();
      try {
        await _saveAppId(value);
        _checkOpen();
        if (generation == _settingGeneration) {
          _confirmedAppId = value;
          _pendingAppId = null;
          _appIdFailed = false;
          _changed();
        }
      } catch (_) {
        if (!_closed && generation == _settingGeneration) {
          _appIdFailed = true;
          _pendingAppId = null;
          _changed();
        }
        throw const OwnerUnavailableException();
      }
    });
    _appIdBarrier = saving;
    _settingsTail = saving.then<void>((_) {}, onError: (Object _) {});
    return saving.then((_) => _reply(null));
  }

  Future<Map<String, Object?>> _startQr(
    String? appId,
    OwnerCallContext context,
  ) async {
    final generation = _challengeGeneration;
    final epoch = _account.sessionEpoch;
    final connection = Object();
    _connections[context.connectionId] = connection;
    _challenges.removeWhere(
      (_, challenge) => challenge.connectionId == context.connectionId,
    );
    final barrier = _appIdBarrier;
    await barrier;
    _checkChallengeGeneration(generation, epoch, context, connection);
    final code = await _account.startQrAuth(appIdOverride: appId);
    _checkChallengeGeneration(generation, epoch, context, connection);
    if (_challenges.length >= 8) {
      _challenges.remove(_challenges.keys.first);
    }
    _challenges[code.uid] = _Challenge(
      code,
      context.connectionId,
      epoch,
      generation,
      connection,
    );
    return _reply({
      'uid': code.uid,
      'time': code.time,
      'qrCodeContent': code.qrCodeContent,
    });
  }

  _Challenge _challenge(String uid, OwnerCallContext context) {
    final challenge = _challenges[uid];
    if (challenge == null || challenge.connectionId != context.connectionId) {
      throw const OwnerProtocolException();
    }
    _checkChallengeGeneration(
      challenge.generation,
      challenge.epoch,
      context,
      challenge.connection,
    );
    return challenge;
  }

  Future<Map<String, Object?>> _pollQr(_Challenge challenge) async {
    final status = await _account.pollQrStatus(challenge.code);
    _checkOpen();
    if (challenge.epoch != _account.sessionEpoch ||
        challenge.generation != _challengeGeneration ||
        !identical(
          _connections[challenge.connectionId],
          challenge.connection,
        ) ||
        !identical(_challenges[challenge.code.uid], challenge)) {
      throw const OwnerUnavailableException();
    }
    return _reply({'statusCode': status.statusCode, 'kind': status.kind.name});
  }

  Future<Map<String, Object?>> _authorize(
    int intent,
    Future<Cloud115User> Function() action,
    OwnerCallContext context,
  ) async {
    await _appIdBarrier;
    _checkOpen();
    if (intent != _authorityIntent || context.isCancelled()) {
      throw const OwnerUnavailableException();
    }
    final operation = action();
    final epoch = _account.sessionEpoch;
    final profile = await operation;
    if (intent != _authorityIntent) {
      throw const OwnerUnavailableException();
    }
    return _reply(_encodeUser(profile), expectedEpoch: epoch);
  }

  void _checkChallengeGeneration(
    int generation,
    int epoch,
    OwnerCallContext context,
    Object connection,
  ) {
    _checkOpen();
    if (generation != _challengeGeneration ||
        epoch != _account.sessionEpoch ||
        !identical(_connections[context.connectionId], connection) ||
        context.isCancelled()) {
      throw const OwnerUnavailableException();
    }
  }

  Map<String, Object?> _reply(Object? value, {int? expectedEpoch}) {
    _checkOpen();
    if (expectedEpoch != null && expectedEpoch != _account.sessionEpoch) {
      throw const OwnerUnavailableException();
    }
    return {'state': _snapshot(), 'value': value};
  }

  Map<String, Object?> _snapshot() => {
    'revision': _revision,
    'ownerEpoch': _account.sessionEpoch,
    'authorizationGeneration': _account.authorizationGeneration,
    'status': _account.status.name,
    'user': _account.user == null ? null : _encodeUser(_account.user!),
    'appId': _account.appId,
    'appIdConfirmed': _pendingAppId == null && !_appIdFailed,
    'errorMessage': _appIdFailed
        ? _appIdFailure
        : _account.disconnectPending
        ? _disconnectFailure
        : _account.errorMessage == null
        ? null
        : _accountFailure,
    'isConnected': _account.isConnected,
    'hasCredentials': _account.hasCredentials,
    'disconnectPending': _account.disconnectPending,
    'isDisconnecting': _account.isDisconnecting,
  };

  void _changed() {
    if (_closed) return;
    if (_lastOwnerEpoch != _account.sessionEpoch) {
      _lastOwnerEpoch = _account.sessionEpoch;
      _challengeGeneration++;
      _challenges.clear();
    }
    _revision++;
    _emitEvent(OwnerRpcEvent('account', _snapshot()));
  }

  void detach(String connectionId) {
    _connections.remove(connectionId);
    _challenges.removeWhere((_, value) => value.connectionId == connectionId);
  }

  void _checkOpen() {
    if (_closed) throw const OwnerUnavailableException();
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _challenges.clear();
    _connections.clear();
    _account.removeListener(_changed);
  }
}

final class _Challenge {
  const _Challenge(
    this.code,
    this.connectionId,
    this.epoch,
    this.generation,
    this.connection,
  );
  final Open115DeviceCode code;
  final String connectionId;
  final int epoch;
  final int generation;
  final Object connection;
}

final class _AccountState {
  const _AccountState({
    required this.revision,
    required this.ownerEpoch,
    required this.authorizationGeneration,
    required this.status,
    required this.user,
    required this.appId,
    required this.appIdConfirmed,
    required this.errorMessage,
    required this.isConnected,
    required this.hasCredentials,
    required this.disconnectPending,
    required this.isDisconnecting,
  });

  factory _AccountState.empty(String appId) => _AccountState(
    revision: 0,
    ownerEpoch: 0,
    authorizationGeneration: null,
    status: AuthStatus.disconnected,
    user: null,
    appId: appId,
    appIdConfirmed: true,
    errorMessage: null,
    isConnected: false,
    hasCredentials: false,
    disconnectPending: false,
    isDisconnecting: false,
  );

  factory _AccountState.decode(Object? raw) {
    final map = _map(raw);
    _fields(map, const {
      'revision',
      'ownerEpoch',
      'authorizationGeneration',
      'status',
      'user',
      'appId',
      'appIdConfirmed',
      'errorMessage',
      'isConnected',
      'hasCredentials',
      'disconnectPending',
      'isDisconnecting',
    });
    final statusName = _string(map, 'status', 32);
    final status = AuthStatus.values
        .where((value) => value.name == statusName)
        .firstOrNull;
    if (status == null) throw const OwnerProtocolException();
    final generation = map['authorizationGeneration'];
    if (generation != null &&
        (generation is! int ||
            generation <= 0 ||
            generation > _maximumInteger)) {
      throw const OwnerProtocolException();
    }
    final error = map['errorMessage'];
    if (error != null && error is! String) {
      throw const OwnerProtocolException();
    }
    final connected = _boolean(map, 'isConnected');
    final credentials = _boolean(map, 'hasCredentials');
    final pending = _boolean(map, 'disconnectPending');
    final disconnecting = _boolean(map, 'isDisconnecting');
    final user = map['user'] == null ? null : _decodeUser(map['user']);
    if ((connected &&
            (status != AuthStatus.connected || !credentials || user == null)) ||
        (pending && (connected || credentials)) ||
        (disconnecting && !pending)) {
      throw const OwnerProtocolException();
    }
    return _AccountState(
      revision: _integer(map, 'revision'),
      ownerEpoch: _integer(map, 'ownerEpoch'),
      authorizationGeneration: generation as int?,
      status: status,
      user: user,
      appId: _string(map, 'appId', 256),
      appIdConfirmed: _boolean(map, 'appIdConfirmed'),
      errorMessage: error == null
          ? null
          : error == _appIdFailure
          ? _appIdFailure
          : pending
          ? _disconnectFailure
          : _accountFailure,
      isConnected: connected,
      hasCredentials: credentials,
      disconnectPending: pending,
      isDisconnecting: disconnecting,
    );
  }

  final int revision;
  final int ownerEpoch;
  final int? authorizationGeneration;
  final AuthStatus status;
  final Cloud115User? user;
  final String appId;
  final bool appIdConfirmed;
  final String? errorMessage;
  final bool isConnected;
  final bool hasCredentials;
  final bool disconnectPending;
  final bool isDisconnecting;
}

String _normalizeAppId(String value) {
  final trimmed = value.trim();
  if (trimmed.length > 256) throw const OwnerProtocolException();
  return trimmed.isEmpty ? Open115Config.defaultAppId : trimmed;
}

Map<String, Object?> _encodeUser(Cloud115User user) => {
  'userId': user.userId,
  'userName': user.userName,
  'avatarUrl': user.avatarUrl,
  'vipLevel': user.vipLevel,
  'totalSpaceBytes': user.totalSpaceBytes,
  'usedSpaceBytes': user.usedSpaceBytes,
};

Cloud115User _decodeUser(Object? raw) {
  final map = _map(raw);
  _fields(map, const {
    'userId',
    'userName',
    'avatarUrl',
    'vipLevel',
    'totalSpaceBytes',
    'usedSpaceBytes',
  });
  final avatar = map['avatarUrl'];
  if (avatar != null && (avatar is! String || avatar.length > 8192)) {
    throw const OwnerProtocolException();
  }
  return Cloud115User(
    userId: _string(map, 'userId', 256),
    userName: _string(map, 'userName', 1024, allowEmpty: true),
    avatarUrl: avatar as String?,
    vipLevel: _string(map, 'vipLevel', 128, allowEmpty: true),
    totalSpaceBytes: _integer(map, 'totalSpaceBytes'),
    usedSpaceBytes: _integer(map, 'usedSpaceBytes'),
  );
}

Map<String, Object?> _map(Object? value) {
  if (value is! Map || value.keys.any((key) => key is! String)) {
    throw const OwnerProtocolException();
  }
  return Map<String, Object?>.from(value);
}

void _fields(
  Map<String, Object?> map,
  Set<String> fields, {
  Set<String> optional = const {},
}) {
  if (map.keys.any((key) => !fields.contains(key)) ||
      fields.difference(optional).any((key) => !map.containsKey(key))) {
    throw const OwnerProtocolException();
  }
}

String _string(
  Map<String, Object?> map,
  String key,
  int maximumLength, {
  bool allowEmpty = false,
}) {
  final value = map[key];
  if (value is! String ||
      (!allowEmpty && value.isEmpty) ||
      value.length > maximumLength) {
    throw const OwnerProtocolException();
  }
  return value;
}

int _integer(Map<String, Object?> map, String key) {
  final value = map[key];
  if (value is! int || value < 0 || value > _maximumInteger) {
    throw const OwnerProtocolException();
  }
  return value;
}

bool _boolean(Map<String, Object?> map, String key) {
  final value = map[key];
  if (value is! bool) throw const OwnerProtocolException();
  return value;
}
