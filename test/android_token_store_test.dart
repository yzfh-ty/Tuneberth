import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/testing.dart';
import 'package:tuneberth/core/auth/android_token_store.dart';
import 'package:tuneberth/core/auth/auth_session.dart';
import 'package:tuneberth/core/auth/auth_tokens.dart';
import 'package:tuneberth/core/auth/cloud115_user.dart';
import 'package:tuneberth/core/auth/token_store.dart';
import 'package:tuneberth/core/network/open115_client.dart';

const _channel = MethodChannel('tuneberth/credentials');
AuthTokens _tokens(String prefix) => AuthTokens(
  accessToken: '$prefix-access-fixture',
  refreshToken: '$prefix-refresh-fixture',
);

final class _Legacy implements TokenStore {
  _Legacy();

  AuthTokens? stored;
  int reads = 0;
  int clears = 0;
  bool failRead = false;
  bool failClear = false;
  Future<void> Function()? onRead;

  @override
  Future<AuthTokens?> read() async {
    reads++;
    if (failRead) throw StateError('private legacy failure fixture');
    await onRead?.call();
    return stored;
  }

  @override
  Future<void> write(AuthTokens tokens) async => stored = tokens;

  @override
  Future<void> clear() async {
    clears++;
    if (failClear) throw StateError('private cleanup failure fixture');
    stored = null;
  }
}

/// Models the documented platform contract. Actual encryption/SQLite and
/// process-death acceptance need the Android plugin/device tests separately.
final class _Native {
  int revision = 0;
  int authorizationGeneration = 0;
  bool initialized = false;
  String? payload;
  final calls = <MethodCall>[];
  Future<void> Function(MethodCall)? before;
  Object? Function(MethodCall, Object?)? response;

  Map<String, Object?> snapshot({bool includePayload = true}) => {
    'version': 2,
    'initialized': initialized,
    'revision': revision,
    'authorizationGeneration': authorizationGeneration,
    if (includePayload) 'payload': payload,
  };

  void replace(AuthTokens? value) {
    initialized = true;
    revision++;
    authorizationGeneration++;
    payload = value?.toJsonString();
  }

  Future<Object?> handle(MethodCall call) async {
    calls.add(call);
    await before?.call(call);
    final args = call.arguments as Map?;
    Object? reply;
    switch (call.method) {
      case 'snapshot':
        reply = snapshot();
      case 'revision' || 'observeForReplacement':
        reply = snapshot(includePayload: false);
      case 'putIfUninitialized':
        if (!initialized) {
          initialized = true;
          revision++;
          authorizationGeneration++;
          payload = args!['payload'] as String?;
        }
        reply = snapshot();
      case 'write' || 'clear' || 'beginReplacement':
        if (args!['expectedRevision'] != revision) {
          throw PlatformException(
            code: 'revision_conflict',
            message: 'private platform failure fixture',
          );
        }
        if (call.method == 'write' && !initialized) {
          throw PlatformException(code: 'storage_unavailable');
        }
        initialized = true;
        revision++;
        if (call.method != 'write') authorizationGeneration++;
        payload = call.method == 'write' ? args['payload'] as String : null;
        reply = snapshot();
      default:
        throw MissingPluginException();
    }
    return response == null ? reply : response!(call, reply);
  }
}

Matcher _failure(TokenStoreErrorKind kind) =>
    isA<TokenStoreException>().having((error) => error.kind, 'kind', kind);

final class _SessionClient extends Open115Client {
  _SessionClient(this.onRefresh)
    : super(
        httpClient: MockClient((_) async {
          throw StateError('Unexpected fixture HTTP request');
        }),
        minRequestInterval: Duration.zero,
      );

  final Future<AuthTokens> Function(String) onRefresh;
  int profiles = 0;

  @override
  Future<AuthTokens> refreshToken(String refreshToken) =>
      onRefresh(refreshToken);

  @override
  Future<Cloud115User> getUserInfo(String accessToken) async {
    profiles++;
    return const Cloud115User(userId: 'fixture-user', userName: 'fixture');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _Native native;
  late _Legacy legacy;
  late AndroidTokenStore store;

  setUp(() {
    native = _Native();
    legacy = _Legacy();
    store = AndroidTokenStore(legacyStore: legacy, channel: _channel);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, native.handle);
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, null);
  });

  test(
    'AuthSession uses the native replacement fence before token import',
    () async {
      final client = _SessionClient((refreshToken) async {
        expect(refreshToken, 'import-refresh-fixture');
        expect(native.initialized, isTrue);
        expect(native.payload, isNull);
        expect(native.revision, 1);
        expect(native.authorizationGeneration, 1);
        return _tokens('connected');
      });
      final session = AuthSession(tokenStore: store, client: client);
      addTearDown(session.dispose);
      addTearDown(client.dispose);
      await session.signInWithTokens(refreshToken: 'import-refresh-fixture');
      expect(native.calls.map((call) => call.method), [
        'observeForReplacement',
        'beginReplacement',
        'write',
      ]);
      expect(session.isConnected, isTrue);
      expect(session.authorizationGeneration, 1);
      expect(native.revision, 2);
      expect(native.payload, _tokens('connected').toJsonString());
      await session.disconnect();
      expect(session.authorizationGeneration, 2);
      expect(native.revision, 3);
      final coldStore = AndroidTokenStore(
        legacyStore: legacy,
        channel: _channel,
      );
      final cold = AuthSession(tokenStore: coldStore, client: client);
      addTearDown(cold.dispose);
      await cold.restore();
      expect(cold.authorizationGeneration, 2);
      expect(cold.hasCredentials, isFalse);
      expect(client.profiles, 1);
    },
  );

  test(
    'migrates an old account once and cleans legacy only after commit',
    () async {
      legacy.stored = _tokens('old');
      final committing = Completer<void>();
      final entered = Completer<void>();
      native.before = (call) async {
        if (call.method == 'putIfUninitialized') {
          entered.complete();
          await committing.future;
        }
      };
      final reading = store.read();
      await entered.future;
      expect(legacy.clears, 0);
      expect(legacy.stored, isNotNull);
      committing.complete();
      expect((await reading)?.accessToken, _tokens('old').accessToken);
      expect(legacy.clears, 1);
      expect(legacy.stored, isNull);
      expect(native.initialized, isTrue);
      expect(native.revision, 1);
      expect((await store.read())?.refreshToken, _tokens('old').refreshToken);
      expect(legacy.reads, 1);
      expect(native.calls.map((call) => call.method), [
        'snapshot',
        'putIfUninitialized',
        'snapshot',
      ]);
    },
  );

  test(
    'a missing old account is committed as an initialized tombstone',
    () async {
      expect(await store.read(), isNull);
      expect(native.initialized, isTrue);
      expect(native.revision, 1);
      expect(native.payload, isNull);
      legacy.stored = _tokens('should-not-revive');
      final restarted = AndroidTokenStore(legacyStore: legacy);
      expect(await restarted.read(), isNull);
      expect(legacy.reads, 1);
    },
  );

  test('a tombstone never reads or revives lingering legacy bytes', () async {
    native.replace(null);
    legacy.stored = _tokens('stale');
    legacy.failRead = true;
    legacy.failClear = true;
    expect(await store.read(), isNull);
    expect(legacy.reads, 0);
    expect(legacy.clears, 1);
    expect(native.calls.map((call) => call.method), ['snapshot']);
    legacy.failClear = false;
    expect(await store.read(), isNull);
    expect(legacy.reads, 0);
    expect(legacy.stored, isNull);
    expect(legacy.clears, 2);
  });

  test(
    'an unreadable legacy snapshot is not converted into a tombstone',
    () async {
      legacy.failRead = true;
      await expectLater(
        store.read(),
        throwsA(_failure(TokenStoreErrorKind.unavailable)),
      );
      expect(native.initialized, isFalse);
      expect(native.calls.map((call) => call.method), ['snapshot']);
      expect(legacy.clears, 0);
    },
  );

  for (final raw in [
    '',
    '{',
    '{}',
    '{"access_token":"access-fixture","refresh_token":"refresh-fixture","expires_at":42}',
  ]) {
    test(
      'real legacy storage preserves unparseable raw bytes: ${raw.length}',
      () async {
        const key = 'tuneberth.open115.tokens.v1';
        FlutterSecureStorage.setMockInitialValues({key: raw});
        const secureStorage = FlutterSecureStorage();
        final realLegacy = SecureTokenStore(storage: secureStorage);
        final migrating = AndroidTokenStore(legacyStore: realLegacy);
        await expectLater(
          migrating.read(),
          throwsA(_failure(TokenStoreErrorKind.invalidData)),
        );
        expect(native.initialized, isFalse);
        expect(native.calls.map((call) => call.method), ['snapshot']);
        expect(await secureStorage.read(key: key), raw);
      },
    );
  }

  test('failed migration does not clear the recoverable old account', () async {
    legacy.stored = _tokens('old');
    native.before = (call) async {
      if (call.method == 'putIfUninitialized') {
        throw PlatformException(code: 'storage_unavailable');
      }
    };
    await expectLater(
      store.read(),
      throwsA(_failure(TokenStoreErrorKind.unavailable)),
    );
    expect(legacy.stored, isNotNull);
    expect(legacy.clears, 0);
    expect(native.initialized, isFalse);
    native.before = null;
    expect((await store.read())?.accessToken, _tokens('old').accessToken);
  });

  test(
    'concurrent migration honors the native winner instead of old tokens',
    () async {
      legacy.stored = _tokens('stale');
      legacy.onRead = () async => native.replace(_tokens('winner'));
      expect((await store.read())?.accessToken, _tokens('winner').accessToken);
      expect(native.revision, 1);
      expect(native.payload, _tokens('winner').toJsonString());
      expect(legacy.stored, isNull);
    },
  );

  test(
    'concurrent logout during migration wins even with old legacy bytes',
    () async {
      legacy.stored = _tokens('stale');
      legacy.onRead = () async => native.replace(null);
      expect(await store.read(), isNull);
      expect(native.payload, isNull);
      expect(native.revision, 1);
      expect(legacy.stored, isNull);
    },
  );

  for (final clear in [false, true]) {
    test(
      'first explicit ${clear ? 'logout' : 'login'} does not decrypt or migrate an old account',
      () async {
        legacy.stored = _tokens('stale');
        legacy.failRead = true;
        if (clear) {
          await store.clear();
        } else {
          await store.beginReplacement();
          await store.write(_tokens('new'));
        }
        expect(legacy.reads, 0);
        expect(legacy.stored, isNull);
        expect(native.calls.map((call) => call.method), [
          'revision',
          if (clear) 'clear' else ...['beginReplacement', 'write'],
        ]);
        expect(native.revision, clear ? 1 : 2);
        expect(native.authorizationGeneration, 1);
        expect(store.authorizationGeneration, 1);
        expect(native.payload, clear ? null : _tokens('new').toJsonString());
      },
    );
  }

  test('an accepted refresh advances only its observed revision', () async {
    native.replace(_tokens('old'));
    await store.read();
    await store.write(_tokens('rotated'));
    await store.write(_tokens('next'));
    final writes = native.calls.where((call) => call.method == 'write');
    expect(writes.map((call) => (call.arguments as Map)['expectedRevision']), [
      1,
      2,
    ]);
    expect(native.revision, 3);
    expect(native.authorizationGeneration, 1);
    expect(store.authorizationGeneration, 1);
    expect(native.payload, _tokens('next').toJsonString());
  });

  test('authorization survives cold restore and ordinary rotations', () async {
    native.replace(_tokens('old'));
    expect(store.authorizationGeneration, isNull);
    await store.read();
    expect(store.authorizationGeneration, 1);
    await store.write(_tokens('rotated'));
    expect(native.revision, 2);
    expect(store.authorizationGeneration, 1);
    final cold = AndroidTokenStore(legacyStore: legacy, channel: _channel);
    expect(cold.authorizationGeneration, isNull);
    expect((await cold.read())?.accessToken, _tokens('rotated').accessToken);
    expect(cold.authorizationGeneration, 1);
    await cold.beginReplacement();
    expect(native.payload, isNull);
    expect(native.revision, 3);
    expect(cold.authorizationGeneration, 2);
    await cold.write(_tokens('replacement'));
    expect(cold.authorizationGeneration, 2);
    await cold.clear();
    expect(cold.authorizationGeneration, 3);
    final signedOut = AndroidTokenStore(legacyStore: legacy, channel: _channel);
    expect(await signedOut.read(), isNull);
    expect(signedOut.authorizationGeneration, 3);
  });

  test(
    'a virgin store cannot mistake a refresh write for explicit login',
    () async {
      await expectLater(
        store.write(_tokens('unconfirmed')),
        throwsA(_failure(TokenStoreErrorKind.invalidData)),
      );
      expect(native.calls.map((call) => call.method), ['revision']);
      expect(native.initialized, isFalse);
      expect(native.payload, isNull);
    },
  );

  test(
    'replacement generation is published only after its durable ACK',
    () async {
      native.replace(_tokens('old'));
      await store.read();
      final commit = Completer<void>();
      final entered = Completer<void>();
      native.before = (call) async {
        if (call.method == 'beginReplacement') {
          entered.complete();
          await commit.future;
        }
      };
      final replacing = store.beginReplacement();
      await entered.future;
      expect(store.authorizationGeneration, 1);
      expect(native.payload, _tokens('old').toJsonString());
      commit.complete();
      await replacing;
      expect(store.authorizationGeneration, 2);
      expect(native.payload, isNull);
    },
  );

  for (final method in ['write', 'clear', 'beginReplacement']) {
    test('a wrong generation $method ACK retains the old CAS fence', () async {
      native.replace(_tokens('old'));
      await store.read();
      native.response = (call, reply) {
        if (call.method != method) return reply;
        final snapshot = Map<String, Object?>.from(reply! as Map);
        snapshot['authorizationGeneration'] = method == 'write' ? 2 : 1;
        return snapshot;
      };
      await expectLater(switch (method) {
        'write' => store.write(_tokens('rotated')),
        'clear' => store.clear(),
        _ => store.beginReplacement(),
      }, throwsA(_failure(TokenStoreErrorKind.invalidData)));
      expect(store.authorizationGeneration, 1);
      native.response = null;
      await expectLater(
        store.write(_tokens('stale')),
        throwsA(_failure(TokenStoreErrorKind.revisionConflict)),
      );
      await store.observeForReplacement();
      await store.beginReplacement();
      await store.write(_tokens('explicit'));
      expect(native.payload, _tokens('explicit').toJsonString());
      expect(store.authorizationGeneration, method == 'write' ? 2 : 3);
    });
  }

  for (final generation in [null, 0, -1, 1.5, 2, 9007199254740992]) {
    test(
      'invalid generation $generation never authorizes a snapshot',
      () async {
        native.replace(_tokens('old'));
        native.response = (_, reply) {
          final snapshot = Map<String, Object?>.from(reply! as Map);
          if (generation == null) {
            snapshot.remove('authorizationGeneration');
          } else {
            snapshot['authorizationGeneration'] = generation;
          }
          return snapshot;
        };
        await expectLater(
          store.read(),
          throwsA(_failure(TokenStoreErrorKind.invalidData)),
        );
        expect(store.authorizationGeneration, isNull);
        expect(legacy.reads, 0);
        expect(legacy.clears, 0);
      },
    );
  }

  for (final clear in [false, true]) {
    test(
      'a stale owner cannot ${clear ? 'clear' : 'overwrite'} a newer login',
      () async {
        native.replace(_tokens('old'));
        await store.read();
        native.replace(_tokens('new'));
        for (var attempt = 0; attempt < 2; attempt++) {
          await expectLater(
            clear ? store.clear() : store.write(_tokens('stale')),
            throwsA(_failure(TokenStoreErrorKind.revisionConflict)),
          );
        }
        expect(native.payload, _tokens('new').toJsonString());
        expect(native.revision, 2);
        expect(
          native.calls.where((call) => call.method == 'revision'),
          isEmpty,
        );
      },
    );
  }

  test('explicit replacement reobserves a revision without decrypting or importing', () async {
    native.replace(_tokens('old'));
    await store.read();
    native.replace(_tokens('new'));
    await expectLater(
      store.clear(),
      throwsA(_failure(TokenStoreErrorKind.revisionConflict)),
    );
    native.calls.clear();
    await store.observeForReplacement();
    await store.clear();
    expect(native.calls.map((call) => call.method), [
      'observeForReplacement',
      'clear',
    ]);
    expect(native.payload, isNull);
    expect(native.revision, 3);
    expect(legacy.reads, 0);
  });

  test(
    'ordinary mutations cannot implicitly reopen a failed native store',
    () async {
      var failedConnection = true;
      native.before = (call) async {
        if (call.method == 'observeForReplacement') {
          failedConnection = false;
        } else if (failedConnection) {
          throw PlatformException(code: 'storage_unavailable');
        }
      };
      for (var attempt = 0; attempt < 2; attempt++) {
        await expectLater(
          store.write(_tokens('candidate')),
          throwsA(_failure(TokenStoreErrorKind.unavailable)),
        );
      }
      expect(native.calls.map((call) => call.method), ['revision', 'revision']);
      expect(native.initialized, isFalse);
      await store.observeForReplacement();
      await store.beginReplacement();
      await store.write(_tokens('explicit'));
      expect(native.calls.map((call) => call.method), [
        'revision',
        'revision',
        'observeForReplacement',
        'beginReplacement',
        'write',
      ]);
      expect(native.payload, _tokens('explicit').toJsonString());
      expect(legacy.reads, 0);
    },
  );

  test(
    'failed explicit connection recovery retains the old CAS fence',
    () async {
      native.replace(_tokens('old'));
      await store.read();
      native.replace(_tokens('new-owner'));
      native.before = (call) async {
        if (call.method == 'observeForReplacement') {
          throw PlatformException(code: 'storage_unavailable');
        }
      };
      await expectLater(
        store.observeForReplacement(),
        throwsA(_failure(TokenStoreErrorKind.unavailable)),
      );
      native.before = null;
      await expectLater(
        store.write(_tokens('stale')),
        throwsA(_failure(TokenStoreErrorKind.revisionConflict)),
      );
      expect(native.payload, _tokens('new-owner').toJsonString());
      expect(native.revision, 2);
    },
  );

  test(
    'read/write/clear calls serialize while a native write is awaiting commit',
    () async {
      native.replace(_tokens('old'));
      await store.read();
      native.calls.clear();
      final commit = Completer<void>();
      final entered = Completer<void>();
      native.before = (call) async {
        if (call.method == 'write') {
          entered.complete();
          await commit.future;
        }
      };
      final write = store.write(_tokens('new'));
      await entered.future;
      final clearing = store.clear();
      final reading = store.read();
      await Future<void>.delayed(Duration.zero);
      expect(native.calls.map((call) => call.method), ['write']);
      commit.complete();
      await write;
      await clearing;
      expect(await reading, isNull);
      expect(native.calls.map((call) => call.method), [
        'write',
        'clear',
        'snapshot',
      ]);
      expect(native.revision, 3);
    },
  );

  test(
    'platform failures are redacted and never fall back to legacy storage',
    () async {
      legacy.stored = _tokens('legacy-secret');
      native.before = (_) async => throw PlatformException(
        code: 'arbitrary_private_code',
        message: 'private-header fixture-secret file-path',
        details: {'access': _tokens('native-private').accessToken},
      );
      try {
        await store.read();
        fail('Expected a safe persistence failure');
      } catch (error) {
        expect(error, _failure(TokenStoreErrorKind.unavailable));
        expect('$error', isNot(contains('private')));
        expect('$error', isNot(contains('fixture-secret')));
        expect(
          '$error',
          isNot(contains(_tokens('native-private').accessToken)),
        );
      }
      expect(legacy.reads, 0);
      expect(legacy.clears, 0);
    },
  );

  test('missing native registration fails closed', () async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, null);
    await expectLater(
      store.read(),
      throwsA(_failure(TokenStoreErrorKind.unavailable)),
    );
    expect(legacy.reads, 0);
    expect(legacy.clears, 0);
  });

  final invalidSnapshots = <String, Object?>{
    'missing': null,
    'version': {
      'version': 3,
      'initialized': true,
      'revision': 1,
      'authorizationGeneration': 1,
      'payload': null,
    },
    'boolean': {
      'version': 2,
      'initialized': 'true',
      'revision': 1,
      'authorizationGeneration': 1,
      'payload': null,
    },
    'fraction': {
      'version': 2,
      'initialized': true,
      'revision': 1.5,
      'authorizationGeneration': 1,
      'payload': null,
    },
    'negative': {
      'version': 2,
      'initialized': true,
      'revision': -1,
      'authorizationGeneration': 1,
      'payload': null,
    },
    'overflow': {
      'version': 2,
      'initialized': true,
      'revision': 9007199254740992,
      'authorizationGeneration': 1,
      'payload': null,
    },
    'missing-payload': {
      'version': 2,
      'initialized': true,
      'revision': 1,
      'authorizationGeneration': 1,
    },
    'virgin-with-revision': {
      'version': 2,
      'initialized': false,
      'revision': 1,
      'authorizationGeneration': 0,
      'payload': null,
    },
    'initialized-with-zero': {
      'version': 2,
      'initialized': true,
      'revision': 0,
      'authorizationGeneration': 1,
      'payload': null,
    },
    'empty-token': {
      'version': 2,
      'initialized': true,
      'revision': 1,
      'authorizationGeneration': 1,
      'payload': '{}',
    },
    'wrong-payload-type': {
      'version': 2,
      'initialized': true,
      'revision': 1,
      'authorizationGeneration': 1,
      'payload': 42,
    },
    'virgin-with-payload': {
      'version': 2,
      'initialized': false,
      'revision': 0,
      'authorizationGeneration': 0,
      'payload': _tokens('invalid').toJsonString(),
    },
  };
  for (final fixture in invalidSnapshots.entries) {
    test('rejects malformed native snapshot: ${fixture.key}', () async {
      native.response = (_, _) => fixture.value;
      await expectLater(
        store.read(),
        throwsA(_failure(TokenStoreErrorKind.invalidData)),
      );
      expect(legacy.reads, 0);
      expect(legacy.clears, 0);
    });
  }

  test(
    'oversized native and proposed payloads are rejected before use',
    () async {
      final huge = AuthTokens(accessToken: 'a' * 65536, refreshToken: 'r');
      native.replace(huge);
      await expectLater(
        store.read(),
        throwsA(_failure(TokenStoreErrorKind.invalidData)),
      );
      native.calls.clear();
      await expectLater(
        store.write(huge),
        throwsA(_failure(TokenStoreErrorKind.invalidData)),
      );
      expect(native.calls, isEmpty);
      expect(legacy.reads, 0);
    },
  );

  test('empty proposed tokens never reach native storage', () async {
    await expectLater(
      store.write(const AuthTokens(accessToken: ' ', refreshToken: '')),
      throwsA(_failure(TokenStoreErrorKind.invalidData)),
    );
    expect(native.calls, isEmpty);
  });

  for (final malformedAck in [
    'old-revision',
    'other-payload',
    'uninitialized',
  ]) {
    test(
      'an invalid $malformedAck acknowledgement cannot authorize future writes',
      () async {
        native.replace(_tokens('old'));
        await store.read();
        native.response = (call, reply) {
          if (call.method != 'write') return reply;
          return {
            'version': 2,
            'initialized': malformedAck != 'uninitialized',
            'revision': malformedAck == 'old-revision' ? 1 : 2,
            'authorizationGeneration': 1,
            'payload': malformedAck == 'other-payload'
                ? _tokens('unexpected').toJsonString()
                : _tokens('new').toJsonString(),
          };
        };
        await expectLater(
          store.write(_tokens('new')),
          throwsA(_failure(TokenStoreErrorKind.invalidData)),
        );
        native.response = null;
        await expectLater(
          store.write(_tokens('stale')),
          throwsA(_failure(TokenStoreErrorKind.revisionConflict)),
        );
        expect(native.payload, _tokens('new').toJsonString());
        await store.observeForReplacement();
        await store.write(_tokens('explicit'));
        expect(native.payload, _tokens('explicit').toJsonString());
      },
    );
  }

  test('revision exhaustion never invokes a mutation', () async {
    native.initialized = true;
    native.revision = 9007199254740991;
    native.authorizationGeneration = 1;
    await expectLater(
      store.clear(),
      throwsA(_failure(TokenStoreErrorKind.unavailable)),
    );
    expect(native.calls.map((call) => call.method), ['revision']);
  });
}
