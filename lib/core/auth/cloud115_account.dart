import 'package:flutter/foundation.dart';

import '../network/open115_models.dart';
import 'cloud115_user.dart';

enum AuthStatus { disconnected, restoring, authorizing, connected, error }

/// Account commands and observable state available to player consumers.
///
/// The authentication owner alone stores credentials, refreshes tokens and
/// executes authenticated HTTP requests. A connection to that owner exposes
/// this contract without also exposing those execution capabilities or taking
/// ownership of the runtime's lifetime.
abstract interface class Cloud115Account implements Listenable {
  AuthStatus get status;
  Cloud115User? get user;
  String get appId;
  String? get errorMessage;
  int get sessionEpoch;

  /// Last acknowledged persistent authorization, when the store supports it.
  /// Null during unconfirmed replacement/revocation; never use sessionEpoch
  /// or a token rotation revision to authorize recovery after process death.
  int? get authorizationGeneration;
  bool get isConnected;
  bool get hasCredentials;
  bool get disconnectPending;
  bool get isDisconnecting;

  void setAppId(String value);
  Future<void> restore();
  Future<Open115DeviceCode> startQrAuth({String? appIdOverride});
  Future<Open115QrStatus> pollQrStatus(Open115DeviceCode deviceCode);
  Future<Cloud115User> completeQrAuth(Open115DeviceCode deviceCode);
  Future<Cloud115User> signInWithTokens({
    String accessToken = '',
    required String refreshToken,
  });
  void cancelAuthorizing();
  Future<void> disconnect();
}
