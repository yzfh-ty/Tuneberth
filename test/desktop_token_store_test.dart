import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:tuneberth/core/auth/auth_session.dart';
import 'package:tuneberth/core/auth/auth_tokens.dart';
import 'package:tuneberth/core/auth/cloud115_user.dart';
import 'package:tuneberth/core/auth/desktop_token_store.dart';
import 'package:tuneberth/core/auth/token_store.dart';
import 'package:tuneberth/core/network/open115_client.dart';

AuthTokens _tokens(String prefix) => AuthTokens(
  accessToken: '$prefix-access-fixture',
  refreshToken: '$prefix-refresh-fixture',
);

Matcher _failure(TokenStoreErrorKind kind) =>
    isA<TokenStoreException>().having((e) => e.kind, 'kind', kind);

final class _Storage extends FlutterSecureStorage {
  String? raw;
  bool failRead = false;
  bool failWrite = false;
  bool failAfterWrite = false;
  bool discardWrite = false;
  int reads = 0;
  int writes = 0;
  Future<void> Function()? beforeWrite;

  @override
  Future<String?> read({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    expect(key, DesktopTokenStore.storageKey);
    reads++;
    if (failRead) throw StateError('private-storage-path-fixture');
    return raw;
  }

  @override
  Future<void> write({
    required String key,
    required String? value,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    expect(key, DesktopTokenStore.storageKey);
    expect(value, isNotNull);
    writes++;
    await beforeWrite?.call();
    if (failWrite) throw StateError('private-storage-write-fixture');
    if (!discardWrite) raw = value;
    if (failAfterWrite) throw StateError('private-storage-ack-fixture');
  }
}

final class _Client extends Open115Client {
  _Client()
    : super(
        httpClient: MockClient(
          (_) async => throw StateError('unexpected HTTP'),
        ),
      );

  int profiles = 0;

  @override
  Future<Cloud115User> getUserInfo(String accessToken) async {
    profiles++;
    return const Cloud115User(userId: 'fixture-user', userName: 'Fixture');
  }

  @override
  Future<AuthTokens> refreshToken(String refreshToken) async =>
      _tokens('rotated');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory directory;
  late _Storage storage;
  late DesktopTokenStore store;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('tuneberth-credentials-');
    storage = _Storage();
    store = DesktopTokenStore(supportDirectory: directory, storage: storage);
  });

  tearDown(() async {
    if (await directory.exists()) await directory.delete(recursive: true);
  });

  DesktopTokenStore cold() =>
      DesktopTokenStore(supportDirectory: directory, storage: storage);

  Map<String, dynamic> envelope() =>
      jsonDecode(storage.raw!) as Map<String, dynamic>;

  test('migrates the legacy key once and preserves identity across refresh and restart', () async {
    storage.raw = _tokens('legacy').toJsonString();
    expect(store.authorizationGeneration, isNull);
    expect((await store.read())!.accessToken, 'legacy-access-fixture');
    expect(store.authorizationGeneration, 1);
    expect(envelope()['revision'], 1);
    expect(storage.writes, 1);
    await store.write(_tokens('rotated'));
    expect(store.authorizationGeneration, 1);
    expect(envelope()['revision'], 2);
    final restarted = cold();
    expect((await restarted.read())!.accessToken, 'rotated-access-fixture');
    expect(restarted.authorizationGeneration, 1);
    expect(storage.writes, 2);
    await restarted.beginReplacement();
    expect(restarted.authorizationGeneration, 2);
    expect(envelope()['payload'], isNull);
    await restarted.write(_tokens('another'));
    expect(restarted.authorizationGeneration, 2);
    await restarted.clear();
    expect(restarted.authorizationGeneration, 3);
    final signedOut = cold();
    expect(await signedOut.read(), isNull);
    expect(signedOut.authorizationGeneration, 3);
    expect(storage.writes, 5);
    expect(
      await File(p.join(directory.path, DesktopTokenStore.lockName))
          .readAsBytes(),
      isEmpty,
    );
  });

  test('a virgin read commits an encrypted signed-out marker', () async {
    expect(await store.read(), isNull);
    expect(store.authorizationGeneration, 1);
    expect(envelope()['payload'], isNull);
    expect(storage.writes, 1);
    expect(await cold().read(), isNull);
    expect(storage.writes, 1);
  });

  test('explicit initial replacement may revoke without reading legacy credentials', () async {
    await store.observeForReplacement();
    expect(storage.writes, 0);
    await store.beginReplacement();
    await store.write(_tokens('imported'));
    expect(store.authorizationGeneration, 1);
    expect(envelope()['revision'], 2);
  });

  test('a virgin ordinary write cannot create an authorization', () async {
    await expectLater(
      store.write(_tokens('new')),
      throwsA(_failure(TokenStoreErrorKind.invalidData)),
    );
    expect(storage.raw, isNull);
    expect(storage.writes, 0);
  });

  test('stale refresh cannot overwrite another graph authorization', () async {
    await store.read();
    final replacement = cold();
    await replacement.observeForReplacement();
    await replacement.beginReplacement();
    await replacement.write(_tokens('new-account'));
    final saved = storage.raw;
    await expectLater(
      store.write(_tokens('old-refresh')),
      throwsA(_failure(TokenStoreErrorKind.revisionConflict)),
    );
    expect(storage.raw, saved);
    expect(store.authorizationGeneration, 1);
    expect((await store.read())!.accessToken, 'new-account-access-fixture');
    expect(store.authorizationGeneration, 2);
  });

  test(
    'an unobserved cold writer cannot adopt an existing authorization',
    () async {
      await store.beginReplacement();
      await store.write(_tokens('current'));
      final before = storage.raw;
      final unobserved = cold();
      await expectLater(
        unobserved.write(_tokens('stale')),
        throwsA(_failure(TokenStoreErrorKind.invalidData)),
      );
      expect(storage.raw, before);
      expect(unobserved.authorizationGeneration, isNull);
    },
  );

  test(
    'stale clear requires a fresh explicit replacement observation',
    () async {
      await store.read();
      final newer = cold();
      await newer.observeForReplacement();
      await newer.beginReplacement();
      await newer.write(_tokens('newer'));
      await expectLater(
        store.clear(),
        throwsA(_failure(TokenStoreErrorKind.revisionConflict)),
      );
      expect(envelope()['payload'], isNotNull);
      await store.observeForReplacement();
      await store.clear();
      expect(store.authorizationGeneration, 3);
      expect(envelope()['payload'], isNull);
    },
  );

  test(
    'overlapping graph stores serialize CAS rather than both committing',
    () async {
      await store.read();
      final other = cold();
      await other.read();
      final entered = Completer<void>();
      final release = Completer<void>();
      storage.beforeWrite = () async {
        if (!entered.isCompleted) entered.complete();
        await release.future;
      };
      final first = store.write(_tokens('first'));
      await entered.future;
      final second = expectLater(
        other.write(_tokens('second')),
        throwsA(_failure(TokenStoreErrorKind.revisionConflict)),
      );
      await Future<void>.delayed(Duration.zero);
      expect(storage.writes, 2);
      release.complete();
      await first;
      await second;
      expect((await cold().read())!.accessToken, 'first-access-fixture');
      expect(envelope()['revision'], 2);
    },
  );

  test('write failure before or after mutation keeps the old acknowledged observation', () async {
    await store.read();
    storage.failWrite = true;
    await expectLater(
      store.beginReplacement(),
      throwsA(_failure(TokenStoreErrorKind.unavailable)),
    );
    expect(store.authorizationGeneration, 1);
    storage.failWrite = false;
    storage.failAfterWrite = true;
    await expectLater(
      store.beginReplacement(),
      throwsA(_failure(TokenStoreErrorKind.unavailable)),
    );
    expect(store.authorizationGeneration, 1);
    expect(envelope()['authorizationGeneration'], 2);
    storage.failAfterWrite = false;
    await expectLater(
      store.clear(),
      throwsA(_failure(TokenStoreErrorKind.revisionConflict)),
    );
    await store.observeForReplacement();
    await store.clear();
    expect(store.authorizationGeneration, 3);
  });

  test(
    'write ACK without matching bytes fails closed and releases the lock',
    () async {
      await store.read();
      storage.discardWrite = true;
      await expectLater(
        store.beginReplacement(),
        throwsA(_failure(TokenStoreErrorKind.invalidData)),
      );
      expect(store.authorizationGeneration, 1);
      storage.discardWrite = false;
      await cold().clear();
      expect(envelope()['authorizationGeneration'], 2);
    },
  );

  test(
    'storage errors are safe and do not turn into a signed-out migration',
    () async {
      storage.raw = _tokens('legacy').toJsonString();
      final before = storage.raw;
      storage.failRead = true;
      await expectLater(
        store.read(),
        throwsA(_failure(TokenStoreErrorKind.unavailable)),
      );
      expect(storage.raw, before);
      expect(store.authorizationGeneration, isNull);
      expect(storage.writes, 0);
      storage.failRead = false;
      expect(await store.read(), isNotNull);
    },
  );

  for (final raw in [
    '',
    '{',
    '[]',
    '{"access_token":42}',
    '{"version":2.0,"revision":1,"authorizationGeneration":1,"payload":null}',
    '{"version":2,"revision":1.0,"authorizationGeneration":1,"payload":null}',
    '{"version":2,"revision":1,"authorizationGeneration":0,"payload":null}',
    '{"version":2,"revision":1,"authorizationGeneration":2,"payload":null}',
    '{"version":2,"revision":9007199254740992,"authorizationGeneration":1,"payload":null}',
    '{"version":2,"revision":1,"authorizationGeneration":1,"payload":"bad"}',
    '{"version":2,"revision":1,"authorizationGeneration":1,"payload":false}',
    '{"version":3,"revision":1,"authorizationGeneration":1,"payload":null}',
    '{"version":2,"revision":1,"authorizationGeneration":1,"payload":null,"extra":1}',
    'x' * (64 * 1024 + 1),
  ].indexed) {
    test('invalid record ${raw.$1} preserves every byte', () async {
      storage.raw = raw.$2;
      await expectLater(
        store.read(),
        throwsA(_failure(TokenStoreErrorKind.invalidData)),
      );
      expect(storage.raw, raw.$2);
      expect(storage.writes, 0);
      expect(store.authorizationGeneration, isNull);
    });
  }

  test(
    'revision exhaustion refuses mutation without resetting identity',
    () async {
      storage.raw = jsonEncode({
        'version': 2,
        'revision': 9007199254740991,
        'authorizationGeneration': 123,
        'payload': null,
      });
      await store.read();
      final before = storage.raw;
      await expectLater(
        store.clear(),
        throwsA(_failure(TokenStoreErrorKind.unavailable)),
      );
      expect(storage.raw, before);
      expect(store.authorizationGeneration, 123);
    },
  );

  test('oversized/empty tokens never mutate secure storage', () async {
    await store.read();
    final before = storage.raw;
    for (final tokens in [
      const AuthTokens(accessToken: '', refreshToken: ''),
      AuthTokens(accessToken: 'x' * (64 * 1024), refreshToken: ''),
    ]) {
      await expectLater(
        store.write(tokens),
        throwsA(_failure(TokenStoreErrorKind.invalidData)),
      );
      expect(storage.raw, before);
    }
  });

  test('a lock held by another process prevents credential I/O and is reusable after exit', () async {
    final child = await Process.start(_dartExecutable(), [
      '--disable-dart-dev',
      p.join(
        Directory.current.path,
        'test',
        'support',
        'credential_lock_holder.dart',
      ),
      p.join(directory.path, DesktopTokenStore.lockName),
    ]);
    final lines = child.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter());
    final output = StreamIterator(lines);
    final errors = child.stderr.transform(utf8.decoder).join();
    addTearDown(() async {
      child.kill();
      try {
        await child.stdin.close();
      } on IOException {
        // The helper may already have closed its pipe after releasing the lock.
      }
      await child.exitCode;
      await output.cancel();
      await errors;
    });
    expect(
      await output.moveNext().timeout(const Duration(seconds: 15)),
      isTrue,
    );
    expect(output.current, 'locked');
    final waiting = DesktopTokenStore(
      supportDirectory: directory,
      storage: storage,
      lockTimeout: const Duration(milliseconds: 30),
    );
    await expectLater(
      waiting.read(),
      throwsA(_failure(TokenStoreErrorKind.unavailable)),
    );
    expect(storage.reads, 0);
    expect(storage.writes, 0);
    child.stdin.writeln('release');
    await child.stdin.flush();
    expect(await child.exitCode.timeout(const Duration(seconds: 15)), 0);
    expect(await waiting.read(), isNull);
    expect(waiting.authorizationGeneration, 1);
  });

  test('AuthSession desktop imports, refreshes, cold restores and signs out with durable generations', () async {
    final client = _Client();
    final session = AuthSession(tokenStore: store, client: client);
    addTearDown(client.dispose);
    addTearDown(session.dispose);
    await session.signInWithTokens(
      accessToken: 'import-fixture',
      refreshToken: 'refresh-fixture',
    );
    expect(session.isConnected, isTrue);
    expect(session.authorizationGeneration, 1);
    await session.refreshTokens();
    expect(session.authorizationGeneration, 1);
    final restarted = AuthSession(tokenStore: cold(), client: client);
    addTearDown(restarted.dispose);
    await restarted.restore();
    expect(restarted.isConnected, isTrue);
    expect(restarted.authorizationGeneration, 1);
    await restarted.signInWithTokens(
      accessToken: 'replacement-fixture',
      refreshToken: 'new-refresh-fixture',
    );
    expect(restarted.authorizationGeneration, 2);
    await session.restore();
    expect(session.authorizationGeneration, 2);
    expect(session.sessionEpoch, greaterThan(1));
    await session.disconnect();
    expect(session.authorizationGeneration, 3);
    final signedOut = AuthSession(tokenStore: cold(), client: client);
    addTearDown(signedOut.dispose);
    await signedOut.restore();
    expect(signedOut.hasCredentials, isFalse);
    expect(signedOut.authorizationGeneration, 3);
  });
}

String _dartExecutable() {
  var directory = File(Platform.resolvedExecutable).parent;
  final name = Platform.isWindows ? 'dart.exe' : 'dart';
  if (p.basename(Platform.resolvedExecutable).toLowerCase() == name) {
    return Platform.resolvedExecutable;
  }
  for (var depth = 0; depth < 7; depth++) {
    final candidate = File(p.join(directory.path, 'dart-sdk', 'bin', name));
    if (candidate.existsSync()) return candidate.path;
    directory = directory.parent;
  }
  throw StateError('Could not locate Dart for the credential lock test.');
}
