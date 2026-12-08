import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:path/path.dart' as p;

import 'auth_tokens.dart';
import 'token_store.dart';

/// Desktop credentials and authorization identity in one encrypted record.
///
/// Every cooperating process holds the same OS file lock across read/compare/
/// write/read-back. The authentication isolate's queue covers separate graph
/// stores: POSIX locks alone do not serialize handles within one process. No
/// credentials are written to the lock file, which must never be deleted while
/// the application is running. The desktop instance guard remains required;
/// desktop authentication must remain in one isolate. This is not a lock
/// against old binaries or external keychain edits. Secure storage must
/// acknowledge its write before it can be observed.
final class DesktopTokenStore implements AuthorizationTokenStore {
  DesktopTokenStore({
    required Directory supportDirectory,
    FlutterSecureStorage? storage,
    Duration lockTimeout = const Duration(seconds: 5),
  }) : _lockFile = File(p.join(supportDirectory.absolute.path, lockName)),
       _storage = storage ?? const FlutterSecureStorage(),
       _lockTimeout = lockTimeout {
    if (lockTimeout.isNegative) throw ArgumentError.value(lockTimeout);
  }

  // Reuse the legacy key, so the migration never leaves a second authoritative
  // credential copy that could resurrect after a signed-out tombstone.
  static const storageKey = 'tuneberth.open115.tokens.v1';
  static const lockName = 'authorization.lock';
  static const _maximumBytes = 64 * 1024;
  static const _maximumInteger = 9007199254740991;
  static Future<void> _operations = Future.value();

  final File _lockFile;
  final FlutterSecureStorage _storage;
  final Duration _lockTimeout;
  _DesktopCredentialSnapshot? _observation;

  @override
  int? get authorizationGeneration => _observation?.generation;

  Future<T> _serialize<T>(Future<T> Function() action) {
    final result = _operations.then((_) => action());
    _operations = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  Future<T> _locked<T>(Future<T> Function() action) async {
    RandomAccessFile? handle;
    var acquired = false;
    try {
      await _lockFile.parent.create(recursive: true);
      final type = await FileSystemEntity.type(
        _lockFile.path,
        followLinks: false,
      );
      if (type != FileSystemEntityType.notFound &&
          type != FileSystemEntityType.file) {
        throw const TokenStoreException(TokenStoreErrorKind.unavailable);
      }
      handle = await _lockFile.open(mode: FileMode.append);
      final elapsed = Stopwatch()..start();
      while (!acquired) {
        try {
          await handle.lock(FileLock.exclusive);
          acquired = true;
        } on FileSystemException {
          if (elapsed.elapsed >= _lockTimeout) {
            throw const TokenStoreException(TokenStoreErrorKind.unavailable);
          }
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
      }
      return await action();
    } on TokenStoreException {
      rethrow;
    } catch (_) {
      throw const TokenStoreException(TokenStoreErrorKind.unavailable);
    } finally {
      if (handle != null) {
        try {
          if (acquired) await handle.unlock();
        } catch (_) {
          throw const TokenStoreException(TokenStoreErrorKind.unavailable);
        } finally {
          try {
            await handle.close();
          } catch (_) {
            throw const TokenStoreException(TokenStoreErrorKind.unavailable);
          }
        }
      }
    }
  }

  static _DesktopCredentialSnapshot _decode(String? raw) {
    if (raw == null) {
      return const _DesktopCredentialSnapshot(null, 0, 0, null);
    }
    try {
      if (utf8.encode(raw).length > _maximumBytes) {
        throw const FormatException();
      }
      final value = jsonDecode(raw);
      if (value is! Map<String, dynamic>) throw const FormatException();
      if (!value.containsKey('version')) {
        final legacy = AuthTokens.fromJsonString(raw);
        if (legacy == null) throw const FormatException();
        return _DesktopCredentialSnapshot(raw, 0, 0, legacy);
      }
      if (value.length != 4 ||
          value['version'] is! int ||
          value['version'] != 2 ||
          value['revision'] is! int ||
          value['authorizationGeneration'] is! int ||
          !value.containsKey('payload')) {
        throw const FormatException();
      }
      final revision = value['revision'] as int;
      final generation = value['authorizationGeneration'] as int;
      final payload = value['payload'];
      if (revision <= 0 ||
          revision > _maximumInteger ||
          generation <= 0 ||
          generation > revision ||
          (payload != null && payload is! String)) {
        throw const FormatException();
      }
      final tokens = payload == null
          ? null
          : AuthTokens.fromJsonString(payload as String);
      if (payload != null && tokens == null) throw const FormatException();
      return _DesktopCredentialSnapshot(raw, revision, generation, tokens);
    } catch (_) {
      throw const TokenStoreException(TokenStoreErrorKind.invalidData);
    }
  }

  Future<_DesktopCredentialSnapshot> _snapshot() async =>
      _decode(await _storage.read(key: storageKey));

  Future<_DesktopCredentialSnapshot> _commit({
    required int revision,
    required int generation,
    required AuthTokens? tokens,
  }) async {
    final raw = jsonEncode({
      'version': 2,
      'revision': revision,
      'authorizationGeneration': generation,
      'payload': tokens?.toJsonString(),
    });
    if (utf8.encode(raw).length > _maximumBytes) {
      throw const TokenStoreException(TokenStoreErrorKind.invalidData);
    }
    await _storage.write(key: storageKey, value: raw);
    if (await _storage.read(key: storageKey) != raw) {
      // Lost/malformed acknowledgements never advance the local CAS revision.
      throw const TokenStoreException(TokenStoreErrorKind.invalidData);
    }
    return _decode(raw);
  }

  @override
  Future<AuthTokens?> read() => _serialize(() async {
    final snapshot = await _locked(() async {
      final current = await _snapshot();
      if (current.revision != 0) return current;
      // Migration and the virgin signed-out marker are serialized with writes.
      // Invalid legacy bytes throw before mutation, preserving recoverability.
      return _commit(revision: 1, generation: 1, tokens: current.tokens);
    });
    _observation = snapshot;
    return snapshot.tokens;
  });

  @override
  Future<void> observeForReplacement() => _serialize(() async {
    final snapshot = await _locked(_snapshot);
    _observation = snapshot;
  });

  Future<void> _mutate({
    required bool replaceAuthorization,
    AuthTokens? tokens,
  }) async {
    if (!replaceAuthorization && _observation == null) {
      // A background write must belong to this store's acknowledged snapshot,
      // never adopt another graph's current authorization as its own.
      throw const TokenStoreException(TokenStoreErrorKind.invalidData);
    }
    final snapshot = await _locked(() async {
      final current = await _snapshot();
      final observed = _observation ?? current;
      if (current.raw != observed.raw) {
        throw const TokenStoreException(TokenStoreErrorKind.revisionConflict);
      }
      if (current.revision == _maximumInteger) {
        throw const TokenStoreException(TokenStoreErrorKind.unavailable);
      }
      if (!replaceAuthorization && current.revision == 0) {
        throw const TokenStoreException(TokenStoreErrorKind.invalidData);
      }
      return _commit(
        revision: current.revision + 1,
        generation: current.generation + (replaceAuthorization ? 1 : 0),
        tokens: tokens,
      );
    });
    // The OS lock must be released successfully before publishing an ACK.
    _observation = snapshot;
  }

  @override
  Future<void> write(AuthTokens tokens) => _serialize(() async {
    if (!tokens.hasAnyToken) {
      throw const TokenStoreException(TokenStoreErrorKind.invalidData);
    }
    await _mutate(replaceAuthorization: false, tokens: tokens);
  });

  @override
  Future<void> clear() => _serialize(() => _mutate(replaceAuthorization: true));

  @override
  Future<void> beginReplacement() =>
      _serialize(() => _mutate(replaceAuthorization: true));
}

final class _DesktopCredentialSnapshot {
  const _DesktopCredentialSnapshot(
    this.raw,
    this.revision,
    this.generation,
    this.tokens,
  );

  final String? raw;
  final int revision;
  final int generation;
  final AuthTokens? tokens;
}
