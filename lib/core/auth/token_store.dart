import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import 'auth_tokens.dart';

/// Platform-secure credential storage.
abstract interface class TokenStore {
  Future<AuthTokens?> read();
  Future<void> write(AuthTokens tokens);
  Future<void> clear();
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
    if (raw == null || raw.isEmpty) return null;
    return AuthTokens.fromJsonString(raw);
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
