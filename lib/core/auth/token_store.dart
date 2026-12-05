import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import 'auth_tokens.dart';

/// Platform-secure credential storage.
abstract interface class TokenStore {
  Future<AuthTokens?> read();
  Future<void> write(AuthTokens tokens);
  Future<void> clear();
}

/// Explicit login/logout may replace a newer durable observation. Background
/// refreshes must never use this to retry over another account's revision.
abstract interface class TokenStoreReplacementObserver {
  Future<void> observeForReplacement();
}

/// Persistent authorization identity, separate from token rotation revisions.
///
/// A confirmed explicit login first commits [beginReplacement], revoking the
/// previous credentials even if exchange/refresh subsequently fails. Writes
/// within that authorization preserve its generation; clear advances it.
/// Only acknowledged observations may update [authorizationGeneration].
abstract interface class AuthorizationTokenStore
    implements TokenStore, TokenStoreReplacementObserver {
  int? get authorizationGeneration;
  Future<void> beginReplacement();
}

enum TokenStoreErrorKind { unavailable, revisionConflict, invalidData }

/// A safe persistence failure, without platform exceptions or secret values.
final class TokenStoreException implements Exception {
  const TokenStoreException(this.kind);

  final TokenStoreErrorKind kind;

  String get message => switch (kind) {
    TokenStoreErrorKind.unavailable => '无法保存 115 登录信息，请检查本机存储后重试',
    TokenStoreErrorKind.revisionConflict => '115 登录信息已在其他会话中变更，请重新恢复或连接账号',
    TokenStoreErrorKind.invalidData => '115 登录信息无法安全读取，请重新连接账号',
  };

  @override
  String toString() => 'TokenStoreException: $message';
}

/// Persists OAuth tokens using platform keychain/credential manager.
final class SecureTokenStore implements TokenStore {
  SecureTokenStore({FlutterSecureStorage? storage})
    : _storage = storage ?? const FlutterSecureStorage();

  static const _storageKey = 'tuneberth.open115.tokens.v1';
  final FlutterSecureStorage _storage;

  @override
  Future<AuthTokens?> read() async {
    final raw = await _storage.read(key: _storageKey);
    if (raw == null) return null;
    final tokens = AuthTokens.fromJsonString(raw);
    if (tokens == null) {
      // Existing but unreadable bytes are not an absent account. A migration
      // must preserve them instead of committing an empty account.
      throw const TokenStoreException(TokenStoreErrorKind.invalidData);
    }
    return tokens;
  }

  @override
  Future<void> write(AuthTokens tokens) async {
    await _storage.write(key: _storageKey, value: tokens.toJsonString());
  }

  @override
  Future<void> clear() async {
    await _storage.delete(key: _storageKey);
  }
}

/// In-memory credential store for tests and ephemeral sessions.
final class InMemoryTokenStore implements TokenStore {
  InMemoryTokenStore([this._tokens]);

  AuthTokens? _tokens;

  @override
  Future<AuthTokens?> read() async => _tokens;

  @override
  Future<void> write(AuthTokens tokens) async {
    _tokens = tokens;
  }

  @override
  Future<void> clear() async {
    _tokens = null;
  }
}
