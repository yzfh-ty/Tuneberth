import 'dart:async';

import 'package:flutter/foundation.dart';

import '../core/auth/cloud115_account.dart';
import '../core/auth/cloud115_user.dart';
import '../core/network/open115_models.dart';

/// Graph-facing account admission. The composition retains the underlying
/// execution owner and drains it after accepted gateway/source work finishes.
/// This view never owns credentials, disconnects an account for retirement, or
/// disposes the shared account owner.
final class AppAccountCommands implements Cloud115Account {
  AppAccountCommands({required this._account, this._saveAppId});

  final Cloud115Account _account;
  final Future<void> Function(String value)? _saveAppId;
  final _accepted = <Future<void>>{};
  Future<void>? _draining;
  (int, Object, StackTrace)? _unconfirmedAppIdSave;
  int _appIdSaveGeneration = 0;
  int _confirmedAppIdSaveGeneration = 0;
  bool _accepting = true;

  @override
  AuthStatus get status => _account.status;
  @override
  Cloud115User? get user => _account.user;
  @override
  String get appId => _account.appId;
  @override
  String? get errorMessage => _account.errorMessage;
  @override
  int get sessionEpoch => _account.sessionEpoch;
  @override
  int? get authorizationGeneration => _account.authorizationGeneration;
  @override
  bool get isConnected => _account.isConnected;
  @override
  bool get hasCredentials => _account.hasCredentials;
  @override
  bool get disconnectPending => _account.disconnectPending;
  @override
  bool get isDisconnecting => _account.isDisconnecting;

  @override
  void addListener(VoidCallback listener) => _account.addListener(listener);
  @override
  void removeListener(VoidCallback listener) =>
      _account.removeListener(listener);

  void _requireAdmission() {
    if (!_accepting) throw StateError('账号运行图正在关闭');
  }

  void _runSync(void Function() action) {
    _requireAdmission();
    final completion = Completer<void>();
    _accepted.add(completion.future);
    try {
      action();
    } finally {
      _accepted.remove(completion.future);
      completion.complete();
    }
  }

  Future<T> _run<T>(Future<T> Function() action) {
    try {
      _requireAdmission();
    } catch (error, stack) {
      return Future.error(error, stack);
    }
    // Register before invoking the owner: synchronous state notifications can
    // reenter retirement while the accepted command is still being created.
    final completion = Completer<void>();
    _accepted.add(completion.future);
    void release() {
      _accepted.remove(completion.future);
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

  /// Keep the owner's directive synchronous. Its matching durable save below
  /// owns the asynchronous acknowledgement rather than deferring this intent.
  @override
  void setAppId(String value) => _runSync(() => _account.setAppId(value));

  /// The Android owner confirms AppID persistence outside the preferences
  /// queue. Composition injects that exact acknowledged operation here.
  Future<void> saveAppId(String value) => _run(() async {
    final save = _saveAppId;
    if (save == null) throw StateError('账号运行图没有 AppID 保存器');
    final generation = ++_appIdSaveGeneration;
    try {
      await save(value);
      if (generation > _confirmedAppIdSaveGeneration) {
        _confirmedAppIdSaveGeneration = generation;
      }
      if ((_unconfirmedAppIdSave?.$1 ?? 0) <= generation) {
        _unconfirmedAppIdSave = null;
      }
    } catch (error, stack) {
      // The injected owner serializes AppID mutations. An old reply arriving
      // after a later durable confirmation must not override that confirmation;
      // an older successful reply cannot clear a newer uncertain mutation.
      if (generation > _confirmedAppIdSaveGeneration &&
          generation >= (_unconfirmedAppIdSave?.$1 ?? 0)) {
        _unconfirmedAppIdSave = (generation, error, stack);
      }
      rethrow;
    }
  });

  @override
  Future<void> restore() => _run(_account.restore);

  @override
  Future<Open115DeviceCode> startQrAuth({String? appIdOverride}) =>
      _run(() => _account.startQrAuth(appIdOverride: appIdOverride));

  @override
  Future<Open115QrStatus> pollQrStatus(Open115DeviceCode deviceCode) =>
      _run(() => _account.pollQrStatus(deviceCode));

  @override
  Future<Cloud115User> completeQrAuth(Open115DeviceCode deviceCode) =>
      _run(() => _account.completeQrAuth(deviceCode));

  @override
  Future<Cloud115User> signInWithTokens({
    String accessToken = '',
    required String refreshToken,
  }) => _run(
    () => _account.signInWithTokens(
      accessToken: accessToken,
      refreshToken: refreshToken,
    ),
  );

  /// Old authorization widgets invoke this while disposing after retirement.
  /// Their cleanup must neither submit a new owner directive nor throw.
  @override
  void cancelAuthorizing() {
    if (!_accepting) return;
    _runSync(_account.cancelAuthorizing);
  }

  @override
  Future<void> disconnect() => _run(_account.disconnect);

  /// Pure synchronous admission closure: no owner/native/network callbacks.
  void beginRetirement() => _accepting = false;

  Future<void> drainAccepted() {
    beginRetirement();
    final existing = _draining;
    if (existing != null) return existing;
    final completion = Completer<void>();
    _draining = completion.future;
    unawaited(() async {
      try {
        while (_accepted.isNotEmpty) {
          await Future.wait(_accepted.toList());
        }
        final failure = _unconfirmedAppIdSave;
        if (failure != null) {
          Error.throwWithStackTrace(failure.$2, failure.$3);
        }
        completion.complete();
      } catch (error, stack) {
        completion.completeError(error, stack);
      } finally {
        if (identical(_draining, completion.future)) _draining = null;
      }
    }());
    return completion.future;
  }
}
