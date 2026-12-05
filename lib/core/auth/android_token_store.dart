import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';

import 'auth_tokens.dart';
import 'token_store.dart';

/// Android's acknowledged, encrypted storage for the single authentication
/// owner. The native transaction compares revisions before changing any bytes.
/// This is a persistence fence, not a second token-refresh coordinator.
final class AndroidTokenStore implements AuthorizationTokenStore {
  AndroidTokenStore({TokenStore? legacyStore, MethodChannel? channel})
    : _legacy = legacyStore ?? SecureTokenStore(),
      _channel = channel ?? const MethodChannel('tuneberth/credentials');

  static const _maximumPayloadBytes = 64 * 1024;
  static const _maximumRevision = 9007199254740991;
  final TokenStore _legacy;
  final MethodChannel _channel;
  Future<void> _operations = Future.value();
  _StoreSnapshot? _observation;
  bool _legacyCleared = false;

  @override
  int? get authorizationGeneration => _observation?.authorizationGeneration;

  Future<T> _serialize<T>(Future<T> Function() action) {
    final operation = _operations.then((_) => action());
    _operations = operation.then<void>((_) {}, onError: (Object _) {});
    return operation;
  }

  Future<Object?> _invoke(String method, [Map<String, Object?>? args]) async {
    try {
      return await _channel.invokeMethod<Object?>(method, args);
    } on PlatformException catch (error) {
      throw TokenStoreException(
        error.code == 'revision_conflict'
            ? TokenStoreErrorKind.revisionConflict
            : TokenStoreErrorKind.unavailable,
      );
    } on MissingPluginException {
      // An older or incorrectly registered binary cannot silently fall back to
      // a store whose acknowledgement does not guarantee a durable mutation.
      throw const TokenStoreException(TokenStoreErrorKind.unavailable);
    }
  }

  static _StoreSnapshot _decode(Object? value, {bool withPayload = true}) {
    if (value is! Map ||
        value['version'] != 2 ||
        value['initialized'] is! bool ||
        value['revision'] is! int ||
        value['authorizationGeneration'] is! int) {
      throw const TokenStoreException(TokenStoreErrorKind.invalidData);
    }
    final initialized = value['initialized'] as bool;
    final revision = value['revision'] as int;
    final generation = value['authorizationGeneration'] as int;
    if (revision < 0 ||
        revision > _maximumRevision ||
        (initialized ? revision == 0 : revision != 0) ||
        generation < 0 ||
        generation > revision ||
        (initialized ? generation == 0 : generation != 0) ||
        (withPayload && !value.containsKey('payload'))) {
      throw const TokenStoreException(TokenStoreErrorKind.invalidData);
    }
    final raw = withPayload ? value['payload'] : null;
    if (raw != null &&
        (raw is! String ||
            !initialized ||
            utf8.encode(raw).length > _maximumPayloadBytes ||
            AuthTokens.fromJsonString(raw) == null)) {
      throw const TokenStoreException(TokenStoreErrorKind.invalidData);
    }
    return _StoreSnapshot(initialized, revision, generation, raw as String?);
  }

  Future<void> _clearLegacyAfterCommit() async {
    if (_legacyCleared) return;
    try {
      await _legacy.clear();
      _legacyCleared = true;
    } catch (_) {
      // The immutable native initialization marker, including a tombstone,
      // prevents these old encrypted bytes from ever becoming authoritative.
      // A later read retries cleanup; no transport error or secret is logged.
    }
  }

  @override
  Future<AuthTokens?> read() => _serialize(() async {
    var snapshot = _decode(await _invoke('snapshot'));
    if (!snapshot.initialized) {
      final AuthTokens? legacy;
      try {
        legacy = await _legacy.read();
      } on TokenStoreException {
        rethrow;
      } catch (_) {
        // A failed legacy read is not evidence of an empty account. Do not
        // commit an empty migration and destroy the only recoverable snapshot.
        throw const TokenStoreException(TokenStoreErrorKind.unavailable);
      }
      final payload = legacy?.toJsonString();
      if (payload != null &&
          utf8.encode(payload).length > _maximumPayloadBytes) {
        throw const TokenStoreException(TokenStoreErrorKind.invalidData);
      }
      snapshot = _decode(
        await _invoke('putIfUninitialized', {'payload': payload}),
      );
      if (!snapshot.initialized) {
        throw const TokenStoreException(TokenStoreErrorKind.invalidData);
      }
    }
    _observation = snapshot;
    await _clearLegacyAfterCommit();
    return snapshot.payload == null
        ? null
        : AuthTokens.fromJsonString(snapshot.payload!);
  });

  Future<_StoreSnapshot> _observedState() async {
    final existing = _observation;
    if (existing != null) return existing;
    // An initial mutation can observe metadata without decrypting/importing an
    // old account. It cannot recover a failed native connection implicitly.
    final snapshot = _decode(await _invoke('revision'), withPayload: false);
    return _observation = snapshot;
  }

  @override
  Future<void> observeForReplacement() => _serialize(() async {
    final snapshot = _decode(
      await _invoke('observeForReplacement'),
      withPayload: false,
    );
    _observation = snapshot;
  });

  Future<void> _mutate(String method, String? payload) async {
    final observed = await _observedState();
    final revision = observed.revision;
    final generation = observed.authorizationGeneration;
    if (revision == _maximumRevision) {
      throw const TokenStoreException(TokenStoreErrorKind.unavailable);
    }
    if (method == 'write' && !observed.initialized) {
      // Import is an explicit replacement, never an ordinary refresh of a
      // virgin authorization. It must first commit the revocation boundary.
      throw const TokenStoreException(TokenStoreErrorKind.invalidData);
    }
    final snapshot = _decode(
      await _invoke(method, {
        'expectedRevision': revision,
        if (method == 'write') 'payload': payload,
      }),
    );
    if (!snapshot.initialized ||
        snapshot.revision != revision + 1 ||
        snapshot.authorizationGeneration !=
            generation + (method == 'write' ? 0 : 1) ||
        snapshot.payload != payload) {
      // Keep the prior observation. A lost/malformed acknowledgement must not
      // grant this owner permission to overwrite a later account on retry.
      throw const TokenStoreException(TokenStoreErrorKind.invalidData);
    }
    _observation = snapshot;
    await _clearLegacyAfterCommit();
  }

  @override
  Future<void> write(AuthTokens tokens) => _serialize(() async {
    final payload = tokens.toJsonString();
    if (!tokens.hasAnyToken ||
        utf8.encode(payload).length > _maximumPayloadBytes) {
      throw const TokenStoreException(TokenStoreErrorKind.invalidData);
    }
    await _mutate('write', payload);
  });

  @override
  Future<void> clear() => _serialize(() => _mutate('clear', null));

  @override
  Future<void> beginReplacement() =>
      _serialize(() => _mutate('beginReplacement', null));
}

final class _StoreSnapshot {
  const _StoreSnapshot(
    this.initialized,
    this.revision,
    this.authorizationGeneration,
    this.payload,
  );

  final bool initialized;
  final int revision;
  final int authorizationGeneration;
  final String? payload;
}
