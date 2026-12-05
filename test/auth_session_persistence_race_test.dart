import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:tuneberth/core/auth/auth_session.dart';
import 'package:tuneberth/core/auth/auth_tokens.dart';
import 'package:tuneberth/core/auth/cloud115_user.dart';
import 'package:tuneberth/core/auth/token_store.dart';
import 'package:tuneberth/core/network/open115_client.dart';
import 'package:tuneberth/core/network/open115_exception.dart';
import 'package:tuneberth/core/network/open115_models.dart';

AuthTokens _tokens(String scope) =>
    AuthTokens(accessToken: '$scope-access', refreshToken: '$scope-refresh');

class _Gate {
  final entered = Completer<void>();
  final _release = Completer<void>();

  Future<void> hold() {
    if (!entered.isCompleted) entered.complete();
    return _release.future;
  }

  void open() {
    if (!_release.isCompleted) _release.complete();
  }
}

class _ControlledStore implements TokenStore {
  _ControlledStore(this.stored);

  AuthTokens? stored;
  final events = <String>[];
  Future<void> Function()? beforeRead;
  Future<void> Function(AuthTokens)? beforeWrite;
  Future<void> Function()? beforeClear;

  @override
  Future<AuthTokens?> read() async {
    final snapshot = stored;
    events.add('read:start');
    await beforeRead?.call();
    events.add('read:done');
    return snapshot;
  }

  @override
  Future<void> write(AuthTokens tokens) async {
    events.add('write:${tokens.accessToken}:start');
    await beforeWrite?.call(tokens);
    stored = tokens;
    events.add('write:${tokens.accessToken}:done');
  }

  @override
  Future<void> clear() async {
    events.add('clear:start');
    await beforeClear?.call();
    stored = null;
    events.add('clear:done');
  }
}

/// A deterministic revision fence, including commits whose acknowledgement is
/// lost. Explicit replacement may observe a new revision; refresh may not.
class _RevisionStore extends _ControlledStore
    implements TokenStoreReplacementObserver {
  _RevisionStore(super.stored);

  var nativeRevision = 0;
  int? observedRevision;
  var observations = 0;
  Future<void> Function()? beforeObservation;
  var loseWriteAcknowledgement = false;
  var loseClearAcknowledgement = false;

  @override
  Future<AuthTokens?> read() async {
    observedRevision = nativeRevision;
    return super.read();
  }

  @override
  Future<void> observeForReplacement() async {
    observations++;
    await beforeObservation?.call();
    observedRevision = nativeRevision;
  }

  void checkRevision() {
    if (observedRevision != nativeRevision) {
      throw const TokenStoreException(TokenStoreErrorKind.revisionConflict);
    }
  }

  @override
  Future<void> write(AuthTokens tokens) async {
    checkRevision();
    await super.write(tokens);
    nativeRevision++;
    if (loseWriteAcknowledgement) {
      loseWriteAcknowledgement = false;
      throw const TokenStoreException(TokenStoreErrorKind.invalidData);
    }
    observedRevision = nativeRevision;
  }

  @override
  Future<void> clear() async {
    checkRevision();
    await super.clear();
    nativeRevision++;
    if (loseClearAcknowledgement) {
      loseClearAcknowledgement = false;
      throw const TokenStoreException(TokenStoreErrorKind.invalidData);
    }
    observedRevision = nativeRevision;
  }
}

class _Client extends Open115Client {
  _Client()
    : super(
        httpClient: MockClient((_) async {
          throw StateError('Unexpected fixture transport request');
        }),
        minRequestInterval: Duration.zero,
      );

  final refreshes = <String>[];
  final profiles = <String>[];
  Future<AuthTokens> Function(String)? onRefresh;
  Future<AuthTokens> Function(String)? onExchange;
  Future<Cloud115User> Function(String)? onProfile;

  @override
  Future<Open115DeviceCode> authDeviceCode({
    String clientId = 'fixture-client',
    String? codeVerifier,
  }) async => const Open115DeviceCode(
    uid: 'preview',
    time: 1,
    qrCodeContent: 'fixture:preview',
    sign: 'fixture-sign',
    codeVerifier: 'fixture-verifier',
  );

  @override
  Future<AuthTokens> refreshToken(String refreshToken) async {
    refreshes.add(refreshToken);
    return await onRefresh?.call(refreshToken) ?? _tokens('rotated');
  }

  @override
  Future<AuthTokens> deviceCodeToToken({
    required String uid,
    required String codeVerifier,
  }) async => await onExchange?.call(uid) ?? _tokens(uid);

  @override
  Future<Cloud115User> getUserInfo(String accessToken) async {
    profiles.add(accessToken);
    return await onProfile?.call(accessToken) ??
        Cloud115User(userId: 'user:$accessToken', userName: 'fixture');
  }
}

Future<Object?> _outcome<T>(Future<T> operation) async {
  try {
    return await operation;
  } catch (error) {
    return error;
  }
}

Matcher get _cancelled => isA<Open115Exception>().having(
  (error) => error.kind,
  'kind',
  Open115ErrorKind.cancelled,
);

Future<Cloud115User> _connect(
  AuthSession session,
  String scope, {
  required bool qr,
}) => qr
    ? session.completeQrAuth(
        Open115DeviceCode(
          uid: scope,
          time: 1,
          qrCodeContent: 'fixture:$scope',
          sign: 'fixture-sign',
          codeVerifier: 'fixture-verifier',
        ),
      )
    : session.signInWithTokens(
        accessToken: _tokens(scope).accessToken,
        refreshToken: _tokens(scope).refreshToken,
      );

void main() {
  test(
    'disconnect drains an already-started refresh write before clearing',
    () async {
      final store = _ControlledStore(_tokens('old'));
      final client = _Client();
      final session = AuthSession(tokenStore: store, client: client);
      addTearDown(session.dispose);
      addTearDown(client.dispose);
      await session.restore();
      store.events.clear();
      final write = _Gate();
      addTearDown(write.open);
      store.beforeWrite = (_) => write.hold();

      final refreshing = _outcome(session.refreshTokens());
      await write.entered.future;
      final disconnecting = _outcome(session.disconnect());
      final clearedBeforeWriteFinished = store.events.contains('clear:start');
      write.open();
      final refreshResult = await refreshing;
      final disconnectResult = await disconnecting;

      expect(clearedBeforeWriteFinished, isFalse);
      expect(refreshResult, _cancelled);
      expect(disconnectResult, isNull);
      expect(store.events, [
        'write:rotated-access:start',
        'write:rotated-access:done',
        'clear:start',
        'clear:done',
      ]);
      expect(store.stored, isNull);
      expect(session.status, AuthStatus.disconnected);
      expect(session.hasCredentials, isFalse);
      expect(session.user, isNull);
    },
  );

  test(
    'a refresh response after disconnect cannot write or publish tokens',
    () async {
      final store = _ControlledStore(_tokens('old'));
      final client = _Client();
      final session = AuthSession(tokenStore: store, client: client);
      addTearDown(session.dispose);
      addTearDown(client.dispose);
      await session.restore();
      store.events.clear();
      final response = _Gate();
      addTearDown(response.open);
      client.onRefresh = (_) async {
        await response.hold();
        return _tokens('rotated');
      };
      final notifications = <AuthStatus>[];
      session.addListener(() => notifications.add(session.status));

      final refreshing = _outcome(session.refreshTokens());
      await response.entered.future;
      await session.disconnect();
      response.open();
      expect(await refreshing, _cancelled);
      await Future<void>.delayed(Duration.zero);

      expect(store.events, ['clear:start', 'clear:done']);
      expect(store.stored, isNull);
      expect(session.hasCredentials, isFalse);
      expect(notifications, [AuthStatus.disconnected, AuthStatus.disconnected]);
    },
  );

  for (final qr in [false, true]) {
    final flow = qr ? 'QR connection' : 'token import';

    test('disconnect drains an already-started $flow write', () async {
      final store = _ControlledStore(_tokens('old'));
      final client = _Client();
      final session = AuthSession(tokenStore: store, client: client);
      addTearDown(session.dispose);
      addTearDown(client.dispose);
      await session.restore();
      store.events.clear();
      client.profiles.clear();
      final write = _Gate();
      addTearDown(write.open);
      store.beforeWrite = (_) => write.hold();

      final connecting = _outcome(_connect(session, 'new', qr: qr));
      await write.entered.future;
      final disconnecting = _outcome(session.disconnect());
      final clearedBeforeWriteFinished = store.events.contains('clear:start');
      write.open();
      final connectionResult = await connecting;
      final disconnectResult = await disconnecting;

      expect(clearedBeforeWriteFinished, isFalse);
      expect(connectionResult, _cancelled);
      expect(disconnectResult, isNull);
      expect(store.stored, isNull);
      expect(client.profiles, isEmpty);
      expect(session.status, AuthStatus.disconnected);
      expect(session.hasCredentials, isFalse);
    });

    test(
      'a later $flow commits after an already-started disconnect clear',
      () async {
        final store = _ControlledStore(_tokens('old'));
        final client = _Client();
        final session = AuthSession(tokenStore: store, client: client);
        addTearDown(session.dispose);
        addTearDown(client.dispose);
        await session.restore();
        store.events.clear();
        final clear = _Gate();
        addTearDown(clear.open);
        store.beforeClear = clear.hold;

        final disconnecting = _outcome(session.disconnect());
        await clear.entered.future;
        final connecting = _outcome(_connect(session, 'new', qr: qr));
        await Future<void>.delayed(Duration.zero);
        final wroteBeforeClearFinished = store.events.any(
          (event) => event.startsWith('write:'),
        );
        clear.open();
        expect(await disconnecting, isNull);
        expect(await connecting, isA<Cloud115User>());

        expect(wroteBeforeClearFinished, isFalse);
        expect(store.events, [
          'clear:start',
          'clear:done',
          'write:new-access:start',
          'write:new-access:done',
        ]);
        expect(store.stored?.accessToken, 'new-access');
        expect(session.user?.userId, 'user:new-access');
        expect(session.status, AuthStatus.connected);
      },
    );

    test(
      'a queued $flow write is skipped after a newer connection supersedes it',
      () async {
        final store = _ControlledStore(_tokens('old'));
        final client = _Client();
        final session = AuthSession(tokenStore: store, client: client);
        addTearDown(session.dispose);
        addTearDown(client.dispose);
        await session.restore();
        store.events.clear();
        client.profiles.clear();
        final clear = _Gate();
        addTearDown(clear.open);
        store.beforeClear = clear.hold;

        final disconnecting = _outcome(session.disconnect());
        await clear.entered.future;
        final retired = _outcome(_connect(session, 'retired', qr: qr));
        await Future<void>.delayed(Duration.zero);
        final connecting = _outcome(_connect(session, 'new', qr: false));
        clear.open();

        expect(await disconnecting, isNull);
        expect(await retired, _cancelled);
        expect(await connecting, isA<Cloud115User>());
        expect(
          store.events.where((event) => event.contains('retired')),
          isEmpty,
        );
        expect(client.profiles, ['new-access']);
        expect(store.stored?.accessToken, 'new-access');
        expect(session.user?.userId, 'user:new-access');
      },
    );

    test('a late $flow profile cannot overwrite a newer connection', () async {
      final store = _ControlledStore(_tokens('initial'));
      final client = _Client();
      final session = AuthSession(tokenStore: store, client: client);
      addTearDown(session.dispose);
      addTearDown(client.dispose);
      await session.restore();
      final profile = _Gate();
      addTearDown(profile.open);
      client.onProfile = (accessToken) async {
        if (accessToken == 'retired-access') await profile.hold();
        return Cloud115User(userId: 'user:$accessToken', userName: 'fixture');
      };

      final retired = _outcome(_connect(session, 'retired', qr: qr));
      await profile.entered.future;
      await session.disconnect();
      await _connect(session, 'new', qr: false);
      profile.open();

      expect(await retired, _cancelled);
      expect(store.stored?.accessToken, 'new-access');
      expect(session.user?.userId, 'user:new-access');
      expect(session.status, AuthStatus.connected);
    });
  }

  test('a late QR exchange cannot write after a newer token import', () async {
    final store = _ControlledStore(null);
    final client = _Client();
    final session = AuthSession(tokenStore: store, client: client);
    addTearDown(session.dispose);
    addTearDown(client.dispose);
    final exchange = _Gate();
    addTearDown(exchange.open);
    client.onExchange = (uid) async {
      await exchange.hold();
      return _tokens(uid);
    };

    final retired = _outcome(_connect(session, 'retired', qr: true));
    await exchange.entered.future;
    await session.disconnect();
    await _connect(session, 'new', qr: false);
    exchange.open();

    expect(await retired, _cancelled);
    expect(store.events.where((event) => event.contains('retired')), isEmpty);
    expect(store.stored?.accessToken, 'new-access');
    expect(session.user?.userId, 'user:new-access');
  });

  test('a restore read started before token import cannot publish its old snapshot', () async {
    final store = _ControlledStore(_tokens('old'));
    final client = _Client();
    final session = AuthSession(tokenStore: store, client: client);
    addTearDown(session.dispose);
    addTearDown(client.dispose);
    final read = _Gate();
    addTearDown(read.open);
    store.beforeRead = read.hold;

    final restoring = _outcome(session.restore());
    await read.entered.future;
    final connecting = _outcome(_connect(session, 'new', qr: false));
    read.open();

    expect(await restoring, isNull);
    expect(await connecting, isA<Cloud115User>());
    expect(client.profiles, ['new-access']);
    expect(store.stored?.accessToken, 'new-access');
    expect(session.user?.userId, 'user:new-access');
    expect(session.status, AuthStatus.connected);
  });

  for (final qr in [false, true]) {
    test(
      'restore during pending ${qr ? 'QR' : 'token'} replacement cannot publish the previous account',
      () async {
        final store = _RevisionStore(_tokens('old'));
        final client = _Client();
        final session = AuthSession(tokenStore: store, client: client);
        addTearDown(session.dispose);
        addTearDown(client.dispose);
        await session.restore();
        store.events.clear();
        client.profiles.clear();
        final preparation = _Gate();
        final oldProfile = _Gate();
        addTearDown(preparation.open);
        addTearDown(oldProfile.open);
        store.beforeObservation = preparation.hold;
        client.onProfile = (token) async {
          if (token == 'old-access') await oldProfile.hold();
          return Cloud115User(userId: 'user:$token', userName: 'fixture');
        };

        final connecting = _outcome(_connect(session, 'new', qr: qr));
        await preparation.entered.future;
        final epoch = session.sessionEpoch;
        var restoreFinished = false;
        final restoring = _outcome(session.restore()).then((result) {
          restoreFinished = true;
          return result;
        });
        await Future<void>.delayed(Duration.zero);
        final finishedBeforePreparation = restoreFinished;
        final statusDuringPreparation = session.status;
        preparation.open();
        final connected = await connecting;
        oldProfile.open();

        expect(await restoring, isNull);
        expect(finishedBeforePreparation, isTrue);
        expect(statusDuringPreparation, AuthStatus.authorizing);
        expect(session.sessionEpoch, epoch);
        expect(connected, isA<Cloud115User>());
        expect(client.profiles, ['new-access']);
        expect(store.events, [
          'write:new-access:start',
          'write:new-access:done',
        ]);
        expect(store.stored?.accessToken, 'new-access');
        expect(
          await session.runAuthenticated((token) async => token),
          'new-access',
        );
        expect(session.user?.userId, 'user:new-access');
        expect(session.status, AuthStatus.connected);

        // Once replacement finishes, a later explicit restore works normally.
        await session.restore();
        expect(client.profiles, ['new-access', 'new-access']);
        expect(store.events.skip(2), ['read:start', 'read:done']);
        expect(session.user?.userId, 'user:new-access');
      },
    );

    test(
      'restore cannot interrupt ${qr ? 'QR' : 'token'} replacement after visible authorizing is cancelled',
      () async {
        final store = _ControlledStore(_tokens('old'));
        final client = _Client();
        final session = AuthSession(tokenStore: store, client: client);
        addTearDown(session.dispose);
        addTearDown(client.dispose);
        await session.restore();
        store.events.clear();
        client.profiles.clear();
        final write = _Gate();
        addTearDown(write.open);
        store.beforeWrite = (_) => write.hold();

        final connecting = _outcome(_connect(session, 'new', qr: qr));
        await write.entered.future;
        session.cancelAuthorizing();
        final epoch = session.sessionEpoch;
        var restoreFinished = false;
        final restoring = _outcome(session.restore()).then((result) {
          restoreFinished = true;
          return result;
        });
        await Future<void>.delayed(Duration.zero);
        final finishedBeforeWrite = restoreFinished;
        final statusBeforeWrite = session.status;
        write.open();

        expect(await connecting, isA<Cloud115User>());
        expect(await restoring, isNull);
        expect(finishedBeforeWrite, isTrue);
        expect(statusBeforeWrite, AuthStatus.disconnected);
        expect(session.sessionEpoch, epoch);
        expect(store.events, [
          'write:new-access:start',
          'write:new-access:done',
        ]);
        expect(client.profiles, ['new-access']);
        expect(store.stored?.accessToken, 'new-access');
        expect(
          await session.runAuthenticated((token) async => token),
          'new-access',
        );
        expect(session.user?.userId, 'user:new-access');
        expect(session.status, AuthStatus.connected);
      },
    );
  }

  test('QR preview keeps the connected account available to cancel', () async {
    final store = _ControlledStore(_tokens('old'));
    final client = _Client();
    final session = AuthSession(tokenStore: store, client: client);
    addTearDown(session.dispose);
    addTearDown(client.dispose);
    await session.restore();
    store.events.clear();
    client.profiles.clear();
    final epoch = session.sessionEpoch;

    await session.startQrAuth();
    expect(session.status, AuthStatus.authorizing);
    expect(session.hasCredentials, isTrue);
    expect(session.user?.userId, 'user:old-access');
    await session.restore();
    expect(session.status, AuthStatus.authorizing);
    expect(store.events, isEmpty);
    expect(client.profiles, isEmpty);
    session.cancelAuthorizing();

    expect(session.sessionEpoch, epoch);
    expect(session.status, AuthStatus.connected);
    expect(session.user?.userId, 'user:old-access');
    expect(
      await session.runAuthenticated((token) async => token),
      'old-access',
    );
    await session.restore();
    expect(store.events, ['read:start', 'read:done']);
    expect(client.profiles, ['old-access']);
  });

  test(
    'restore joins a pending disconnect clear without rereading credentials',
    () async {
      final store = _ControlledStore(_tokens('old'));
      final client = _Client();
      final session = AuthSession(tokenStore: store, client: client);
      addTearDown(session.dispose);
      addTearDown(client.dispose);
      await session.restore();
      store.events.clear();
      client.profiles.clear();
      final clear = _Gate();
      addTearDown(clear.open);
      store.beforeClear = clear.hold;

      final disconnecting = _outcome(session.disconnect());
      await clear.entered.future;
      final restoring = _outcome(session.restore());
      await Future<void>.delayed(Duration.zero);
      final readBeforeClearFinished = store.events.contains('read:start');
      clear.open();

      expect(await disconnecting, isNull);
      expect(await restoring, isNull);
      expect(readBeforeClearFinished, isFalse);
      expect(store.events, ['clear:start', 'clear:done']);
      expect(client.profiles, isEmpty);
      expect(store.stored, isNull);
      expect(session.hasCredentials, isFalse);
      expect(session.status, AuthStatus.disconnected);
    },
  );

  test(
    'a new refresh-only import does not join an older account refresh',
    () async {
      final store = _ControlledStore(_tokens('old'));
      final client = _Client();
      final session = AuthSession(tokenStore: store, client: client);
      addTearDown(session.dispose);
      addTearDown(client.dispose);
      await session.restore();
      store.events.clear();
      final oldResponse = _Gate();
      addTearDown(oldResponse.open);
      client.onRefresh = (refreshToken) async {
        if (refreshToken == 'old-refresh') {
          await oldResponse.hold();
          return _tokens('retired');
        }
        return _tokens('new');
      };

      final retired = _outcome(session.refreshTokens());
      await oldResponse.entered.future;
      await session.signInWithTokens(refreshToken: 'new-refresh');
      oldResponse.open();

      expect(await retired, _cancelled);
      expect(client.refreshes, ['old-refresh', 'new-refresh']);
      expect(store.events.where((event) => event.contains('retired')), isEmpty);
      expect(store.stored?.accessToken, 'new-access');
      expect(session.user?.userId, 'user:new-access');
    },
  );

  test('current refreshes stay single-flight and failure cleanup creates no orphan error', () async {
    final store = _ControlledStore(_tokens('old'));
    final client = _Client();
    final session = AuthSession(tokenStore: store, client: client);
    addTearDown(session.dispose);
    addTearDown(client.dispose);
    await session.restore();
    final response = _Gate();
    addTearDown(response.open);
    client.onRefresh = (_) async {
      await response.hold();
      return _tokens('rotated');
    };

    final first = session.refreshTokens();
    final second = session.refreshTokens();
    final both = Future.wait([first, second]);
    await response.entered.future;
    final shared = identical(first, second);
    response.open();
    final results = await both;
    expect(shared, isTrue);
    expect(client.refreshes, ['old-refresh']);
    expect(results.map((tokens) => tokens.accessToken), [
      'rotated-access',
      'rotated-access',
    ]);
    client.onRefresh = (_) async => throw StateError('fixture refresh failure');
    expect(await _outcome(session.refreshTokens()), isStateError);
    await Future<void>.delayed(Duration.zero);
    client.onRefresh = (_) async => _tokens('next');
    expect((await session.refreshTokens()).accessToken, 'next-access');
    expect(store.stored?.accessToken, 'next-access');
  });

  test(
    'failed writes and clears propagate without poisoning later commits',
    () async {
      final store = _ControlledStore(_tokens('old'));
      final client = _Client();
      final session = AuthSession(tokenStore: store, client: client);
      addTearDown(session.dispose);
      addTearDown(client.dispose);
      await session.restore();
      store.beforeWrite = (_) async =>
          throw StateError('fixture write failure');

      expect(await _outcome(session.refreshTokens()), isStateError);
      expect(store.stored?.accessToken, 'old-access');
      expect(
        await session.runAuthenticated((token) async => token),
        'old-access',
      );
      store.beforeClear = () async => throw StateError('fixture clear failure');
      expect(await _outcome(session.disconnect()), isStateError);
      expect(session.hasCredentials, isFalse);
      expect(session.status, AuthStatus.error);
      expect(session.disconnectPending, isTrue);
      expect(session.errorMessage, contains('请重试断开'));
      expect(session.errorMessage, isNot(contains('fixture clear failure')));
      store.beforeWrite = null;
      store.beforeClear = null;

      await _connect(session, 'new', qr: false);
      expect(store.stored?.accessToken, 'new-access');
      expect(session.user?.userId, 'user:new-access');
      expect(session.disconnectPending, isFalse);
      await Future<void>.delayed(Duration.zero);
    },
  );

  test(
    'failed durable clear is explicit and a later disconnect can retry',
    () async {
      final store = _ControlledStore(_tokens('old'));
      final client = _Client();
      final session = AuthSession(tokenStore: store, client: client);
      addTearDown(session.dispose);
      addTearDown(client.dispose);
      await session.restore();
      final epoch = session.sessionEpoch;
      store.beforeClear = () async =>
          throw StateError('private storage detail');

      expect(await _outcome(session.disconnect()), isStateError);
      expect(session.sessionEpoch, greaterThan(epoch));
      expect(session.hasCredentials, isFalse);
      expect(session.user, isNull);
      expect(session.isConnected, isFalse);
      expect(session.disconnectPending, isTrue);
      expect(session.status, AuthStatus.error);
      expect(session.errorMessage, contains('请重试断开'));
      expect(session.errorMessage, isNot(contains('private storage detail')));
      expect(store.stored?.accessToken, 'old-access');
      expect(
        await _outcome(session.runAuthenticated((_) async => 'forbidden')),
        isA<Open115Exception>(),
      );

      store.beforeClear = null;
      await session.disconnect();
      expect(store.stored, isNull);
      expect(session.disconnectPending, isFalse);
      expect(session.status, AuthStatus.disconnected);
      expect(session.errorMessage, isNull);
    },
  );

  test(
    'restore cannot read old credentials or silently retry a failed clear',
    () async {
      final store = _ControlledStore(_tokens('old'));
      final client = _Client();
      final session = AuthSession(tokenStore: store, client: client);
      addTearDown(session.dispose);
      addTearDown(client.dispose);
      await session.restore();
      store.beforeClear = () async =>
          throw StateError('clear still unavailable');
      expect(await _outcome(session.disconnect()), isStateError);
      store.events.clear();
      client.profiles.clear();
      client.refreshes.clear();

      await session.restore();
      expect(store.events, isEmpty);
      expect(client.profiles, isEmpty);
      expect(client.refreshes, isEmpty);
      expect(session.disconnectPending, isTrue);
      expect(session.status, AuthStatus.error);
      expect(session.hasCredentials, isFalse);
      expect(store.stored?.accessToken, 'old-access');

      store.beforeClear = null;
      store.events.clear();
      await session.restore();
      expect(store.events, isEmpty);
      expect(session.disconnectPending, isTrue);
      await session.disconnect();
      expect(store.events, ['clear:start', 'clear:done']);
      expect(client.profiles, isEmpty);
      expect(client.refreshes, isEmpty);
      expect(store.stored, isNull);
      expect(session.disconnectPending, isFalse);
      expect(session.status, AuthStatus.disconnected);
    },
  );

  test('concurrent disconnect and restore join one accepted clear', () async {
    final store = _ControlledStore(_tokens('old'));
    final client = _Client();
    final session = AuthSession(tokenStore: store, client: client);
    addTearDown(session.dispose);
    addTearDown(client.dispose);
    await session.restore();
    store.events.clear();
    client.profiles.clear();
    final clear = _Gate();
    addTearDown(clear.open);
    store.beforeClear = clear.hold;

    final first = session.disconnect();
    final repeated = session.disconnect();
    expect(identical(first, repeated), isTrue);
    expect(session.isDisconnecting, isTrue);
    final restoring = session.restore();
    await clear.entered.future;
    expect(store.events, ['clear:start']);
    expect(session.disconnectPending, isTrue);
    expect(session.hasCredentials, isFalse);
    clear.open();
    await Future.wait([first, repeated, restoring]);

    expect(store.events, ['clear:start', 'clear:done']);
    expect(client.profiles, isEmpty);
    expect(session.isDisconnecting, isFalse);
    expect(session.disconnectPending, isFalse);
    expect(session.status, AuthStatus.disconnected);
  });

  for (final qr in [false, true]) {
    test(
      'a new ${qr ? 'QR' : 'token'} sign-in waits for a failing old clear without inheriting its error',
      () async {
        final store = _ControlledStore(_tokens('old'));
        final client = _Client();
        final session = AuthSession(tokenStore: store, client: client);
        addTearDown(session.dispose);
        addTearDown(client.dispose);
        await session.restore();
        store.events.clear();
        client.profiles.clear();
        final clear = _Gate();
        addTearDown(clear.open);
        store.beforeClear = () async {
          await clear.hold();
          throw StateError('retired clear failure');
        };

        final disconnecting = _outcome(session.disconnect());
        await clear.entered.future;
        final connecting = _outcome(_connect(session, 'new', qr: qr));
        await Future<void>.delayed(Duration.zero);
        expect(store.events, ['clear:start']);
        expect(client.profiles, isEmpty);
        expect(client.refreshes, isEmpty);
        clear.open();

        expect(await disconnecting, isStateError);
        expect(await connecting, isA<Cloud115User>());
        expect(store.events, [
          'clear:start',
          'write:new-access:start',
          'write:new-access:done',
        ]);
        expect(store.stored?.accessToken, 'new-access');
        expect(session.user?.userId, 'user:new-access');
        expect(session.status, AuthStatus.connected);
        expect(session.errorMessage, isNull);
        expect(session.disconnectPending, isFalse);
      },
    );

    test(
      'an unacknowledged ${qr ? 'QR' : 'token'} sign-in cannot leave candidate credentials usable',
      () async {
        final store = _ControlledStore(_tokens('old'));
        final client = _Client();
        final session = AuthSession(tokenStore: store, client: client);
        addTearDown(session.dispose);
        addTearDown(client.dispose);
        await session.restore();
        store.beforeClear = () async => throw StateError('clear failure');
        expect(await _outcome(session.disconnect()), isStateError);
        store.beforeWrite = (_) async => throw StateError('write failure');

        expect(await _outcome(_connect(session, 'new', qr: qr)), isStateError);
        expect(session.status, AuthStatus.error);
        expect(session.disconnectPending, isTrue);
        expect(session.hasCredentials, isFalse);
        expect(session.user, isNull);
        expect(store.stored?.accessToken, 'old-access');
        expect(
          await _outcome(session.runAuthenticated((_) async => 'forbidden')),
          isA<Open115Exception>(),
        );
      },
    );
  }

  for (final qr in [false, true]) {
    test(
      'explicit ${qr ? 'QR' : 'token'} sign-in can recover from a revision conflict without refresh overwriting it',
      () async {
        final store = _RevisionStore(_tokens('old'));
        final client = _Client();
        final session = AuthSession(tokenStore: store, client: client);
        addTearDown(session.dispose);
        addTearDown(client.dispose);
        await session.restore();
        store.stored = _tokens('external');
        store.nativeRevision++;

        expect(
          await _outcome(session.refreshTokens()),
          isA<TokenStoreException>(),
        );
        expect(store.observations, 0);
        expect(store.stored?.accessToken, 'external-access');
        expect(session.hasCredentials, isFalse);
        expect(session.status, AuthStatus.error);

        await _connect(session, 'new', qr: qr);
        expect(store.observations, 1);
        expect(store.stored?.accessToken, 'new-access');
        expect(session.user?.userId, 'user:new-access');
        expect(session.status, AuthStatus.connected);
        expect(session.disconnectPending, isFalse);
      },
    );

    test(
      'explicit ${qr ? 'QR' : 'token'} sign-in can retry after a committed write loses its acknowledgement',
      () async {
        final store = _RevisionStore(_tokens('old'));
        final client = _Client();
        final session = AuthSession(tokenStore: store, client: client);
        addTearDown(session.dispose);
        addTearDown(client.dispose);
        await session.restore();
        store.loseWriteAcknowledgement = true;

        expect(
          await _outcome(_connect(session, 'unconfirmed', qr: qr)),
          isA<TokenStoreException>(),
        );
        expect(store.stored?.accessToken, 'unconfirmed-access');
        expect(session.hasCredentials, isFalse);
        expect(session.status, AuthStatus.error);
        await _connect(session, 'confirmed', qr: qr);
        expect(store.observations, 2);
        expect(store.stored?.accessToken, 'confirmed-access');
        expect(session.user?.userId, 'user:confirmed-access');
        expect(session.status, AuthStatus.connected);
      },
    );
  }

  test('explicit logout retry reobserves a lost acknowledgement while restore never does', () async {
    final store = _RevisionStore(_tokens('old'));
    final client = _Client();
    final session = AuthSession(tokenStore: store, client: client);
    addTearDown(session.dispose);
    addTearDown(client.dispose);
    await session.restore();
    store.loseClearAcknowledgement = true;

    expect(await _outcome(session.disconnect()), isA<TokenStoreException>());
    expect(store.stored, isNull);
    expect(store.observations, 1);
    expect(session.disconnectPending, isTrue);
    expect(session.isDisconnecting, isFalse);
    expect(session.status, AuthStatus.error);
    store.stored = _tokens('external');
    store.nativeRevision++;

    store.events.clear();
    client.profiles.clear();
    await session.restore();
    expect(store.observations, 1);
    expect(store.events, isEmpty);
    expect(client.profiles, isEmpty);
    expect(store.stored?.accessToken, 'external-access');
    expect(session.disconnectPending, isTrue);
    await session.disconnect();
    expect(store.observations, 2);
    expect(store.stored, isNull);
    expect(session.disconnectPending, isFalse);
    expect(session.isDisconnecting, isFalse);
    expect(session.status, AuthStatus.disconnected);
  });

  for (final qr in [false, true]) {
    for (final failWrite in [false, true]) {
      test(
        '${qr ? 'QR' : 'access-token'} import exposes no access token before ${failWrite ? 'failed' : 'acknowledged'} durable write',
        () async {
          final store = _ControlledStore(_tokens('old'));
          final client = _Client();
          final session = AuthSession(tokenStore: store, client: client);
          addTearDown(session.dispose);
          addTearDown(client.dispose);
          await session.restore();
          client.profiles.clear();
          final write = _Gate();
          addTearDown(write.open);
          store.beforeWrite = (_) async {
            await write.hold();
            if (failWrite) throw StateError('fixture unacknowledged write');
          };

          final connecting = _outcome(_connect(session, 'new', qr: qr));
          await write.entered.future;
          expect(session.user, isNull);
          expect(session.hasCredentials, isFalse);
          var calls = 0;
          expect(
            await _outcome(
              session.runAuthenticated((token) async {
                calls++;
                return token;
              }),
            ),
            isA<Open115Exception>(),
          );
          expect(calls, 0);
          expect(client.profiles, isEmpty);
          expect(store.stored?.accessToken, 'old-access');
          write.open();

          if (failWrite) {
            expect(await connecting, isStateError);
            expect(session.hasCredentials, isFalse);
            expect(session.user, isNull);
            expect(session.status, AuthStatus.error);
            expect(client.profiles, isEmpty);
          } else {
            expect(await connecting, isA<Cloud115User>());
            expect(session.status, AuthStatus.connected);
            expect(
              await session.runAuthenticated((token) async => token),
              'new-access',
            );
          }
          expect(calls, 0);
        },
      );
    }

    test(
      '${qr ? 'QR' : 'token'} import retains only acknowledged credentials after a transient profile failure',
      () async {
        final store = _ControlledStore(_tokens('old'));
        final client = _Client();
        final session = AuthSession(tokenStore: store, client: client);
        addTearDown(session.dispose);
        addTearDown(client.dispose);
        await session.restore();
        client.onProfile = (_) async =>
            throw StateError('temporary profile network failure');

        expect(await _outcome(_connect(session, 'new', qr: qr)), isStateError);
        expect(store.stored?.accessToken, 'new-access');
        expect(session.hasCredentials, isTrue);
        expect(session.user, isNull);
        expect(session.disconnectPending, isFalse);
        expect(session.status, AuthStatus.error);
        client.onProfile = null;
        await session.restore();
        expect(session.status, AuthStatus.connected);
        expect(session.user?.userId, 'user:new-access');
        expect(client.refreshes, isEmpty);
      },
    );
  }

  for (final failWrite in [false, true]) {
    test(
      'refresh-only import makes authenticated callers join its ${failWrite ? 'failed' : 'acknowledged'} durable refresh',
      () async {
        final store = _ControlledStore(_tokens('old'));
        final client = _Client();
        final session = AuthSession(tokenStore: store, client: client);
        addTearDown(session.dispose);
        addTearDown(client.dispose);
        await session.restore();
        client.profiles.clear();
        final write = _Gate();
        addTearDown(write.open);
        store.beforeWrite = (_) async {
          await write.hold();
          if (failWrite) {
            throw StateError('fixture rotated token write failure');
          }
        };

        final connecting = _outcome(
          session.signInWithTokens(refreshToken: 'new-refresh'),
        );
        await write.entered.future;
        var calls = 0;
        var requestDone = false;
        final request =
            _outcome(
              session.runAuthenticated((token) async {
                calls++;
                return token;
              }),
            ).then((value) {
              requestDone = true;
              return value;
            });
        await Future<void>.delayed(Duration.zero);
        expect(requestDone, isFalse);
        expect(calls, 0);
        expect(client.profiles, isEmpty);
        expect(client.refreshes, ['new-refresh']);
        write.open();

        if (failWrite) {
          expect(await connecting, isStateError);
          expect(await request, isStateError);
          expect(calls, 0);
          expect(session.hasCredentials, isFalse);
          expect(session.status, AuthStatus.error);
          expect(store.stored?.accessToken, 'old-access');
        } else {
          expect(await connecting, isA<Cloud115User>());
          expect(await request, 'rotated-access');
          expect(calls, 1);
          expect(session.user?.userId, 'user:rotated-access');
          expect(session.status, AuthStatus.connected);
          expect(store.stored?.accessToken, 'rotated-access');
        }
        expect(client.refreshes, ['new-refresh']);
      },
    );
  }

  for (final kind in TokenStoreErrorKind.values) {
    test(
      '${kind.name} replacement observation failure revokes prior credentials before any authentication request',
      () async {
        final store = _RevisionStore(_tokens('old'));
        final client = _Client();
        final session = AuthSession(tokenStore: store, client: client);
        addTearDown(session.dispose);
        addTearDown(client.dispose);
        await session.restore();
        client.profiles.clear();
        client.refreshes.clear();
        final originalEpoch = session.sessionEpoch;
        store.beforeObservation = () async => throw TokenStoreException(kind);

        expect(
          await _outcome(_connect(session, 'new', qr: false)),
          isA<TokenStoreException>(),
        );
        expect(session.sessionEpoch, greaterThan(originalEpoch + 1));
        expect(session.status, AuthStatus.error);
        expect(session.errorMessage, TokenStoreException(kind).message);
        expect(session.hasCredentials, isFalse);
        expect(session.user, isNull);
        expect(client.profiles, isEmpty);
        expect(client.refreshes, isEmpty);
        expect(store.stored?.accessToken, 'old-access');
      },
    );

    test(
      '${kind.name} persistence failure revokes old tokens and in-flight authenticated results',
      () async {
        final store = _ControlledStore(_tokens('old'));
        final client = _Client();
        final session = AuthSession(tokenStore: store, client: client);
        addTearDown(session.dispose);
        addTearDown(client.dispose);
        await session.restore();
        final originalEpoch = session.sessionEpoch;
        final action = _Gate();
        addTearDown(action.open);
        final result = _outcome(
          session.runAuthenticated((_) async {
            await action.hold();
            return 'retired authenticated result';
          }),
        );
        await action.entered.future;
        store.beforeWrite = (_) async => throw TokenStoreException(kind);

        expect(
          await _outcome(session.refreshTokens()),
          isA<TokenStoreException>(),
        );
        expect(session.sessionEpoch, greaterThan(originalEpoch));
        expect(session.status, AuthStatus.error);
        expect(session.errorMessage, TokenStoreException(kind).message);
        expect(session.hasCredentials, isFalse);
        expect(session.user, isNull);
        action.open();
        expect(await result, _cancelled);
      },
    );

    test(
      '${kind.name} restore failure cannot retain old in-memory credentials',
      () async {
        final store = _ControlledStore(_tokens('old'));
        final client = _Client();
        final session = AuthSession(tokenStore: store, client: client);
        addTearDown(session.dispose);
        addTearDown(client.dispose);
        await session.restore();
        client.profiles.clear();
        final originalEpoch = session.sessionEpoch;
        store.beforeRead = () async => throw TokenStoreException(kind);

        await session.restore();
        expect(session.sessionEpoch, greaterThan(originalEpoch));
        expect(session.status, AuthStatus.error);
        expect(session.errorMessage, TokenStoreException(kind).message);
        expect(session.hasCredentials, isFalse);
        expect(session.user, isNull);
        expect(client.profiles, isEmpty);
      },
    );
  }

  test(
    'disconnect queues its clear before a listener starts a new import',
    () async {
      final store = _ControlledStore(_tokens('old'));
      final client = _Client();
      final session = AuthSession(tokenStore: store, client: client);
      addTearDown(session.dispose);
      addTearDown(client.dispose);
      await session.restore();
      store.events.clear();
      Future<Object?>? connecting;
      session.addListener(() {
        if (session.status == AuthStatus.disconnected && connecting == null) {
          connecting = _outcome(_connect(session, 'new', qr: false));
        }
      });

      await session.disconnect();
      expect(await connecting, isA<Cloud115User>());
      expect(store.events, [
        'clear:start',
        'clear:done',
        'write:new-access:start',
        'write:new-access:done',
      ]);
      expect(store.stored?.accessToken, 'new-access');
      expect(session.user?.userId, 'user:new-access');
    },
  );

  test('an authorizing listener can disconnect before import assigns candidate tokens', () async {
    final store = _ControlledStore(_tokens('old'));
    final client = _Client();
    final session = AuthSession(tokenStore: store, client: client);
    addTearDown(session.dispose);
    addTearDown(client.dispose);
    await session.restore();
    store.events.clear();
    client.profiles.clear();
    Future<Object?>? disconnecting;
    session.addListener(() {
      if (session.status == AuthStatus.authorizing && disconnecting == null) {
        disconnecting = _outcome(session.disconnect());
      }
    });

    expect(await _outcome(_connect(session, 'retired', qr: false)), _cancelled);
    expect(await disconnecting, isNull);
    expect(store.events, ['clear:start', 'clear:done']);
    expect(store.stored, isNull);
    expect(client.profiles, isEmpty);
    expect(session.hasCredentials, isFalse);
    expect(session.status, AuthStatus.disconnected);
  });

  test(
    'QR completion publishes revocation before exchanging credentials',
    () async {
      final store = _ControlledStore(_tokens('old'));
      final client = _Client();
      final session = AuthSession(tokenStore: store, client: client);
      addTearDown(session.dispose);
      addTearDown(client.dispose);
      await session.restore();
      store.events.clear();
      var exchanges = 0;
      client.onExchange = (_) async {
        exchanges++;
        return _tokens('unexpected');
      };
      Future<Object?>? disconnecting;
      final statuses = <AuthStatus>[];
      session.addListener(() {
        statuses.add(session.status);
        if (session.status == AuthStatus.authorizing && disconnecting == null) {
          expect(session.hasCredentials, isFalse);
          expect(session.user, isNull);
          disconnecting = _outcome(session.disconnect());
        }
      });

      final connecting = _outcome(_connect(session, 'retired', qr: true));
      expect(session.status, AuthStatus.disconnected);
      expect(statuses, [AuthStatus.authorizing, AuthStatus.disconnected]);
      expect(await connecting, _cancelled);
      expect(await disconnecting, isNull);
      expect(
        statuses.where((status) => status == AuthStatus.authorizing),
        hasLength(1),
      );
      expect(exchanges, 0);
      expect(store.events, ['clear:start', 'clear:done']);
      expect(store.stored, isNull);
      expect(session.status, AuthStatus.disconnected);
    },
  );

  test(
    'an authenticated result after disconnect is not published to its caller',
    () async {
      final store = _ControlledStore(_tokens('old'));
      final client = _Client();
      final session = AuthSession(tokenStore: store, client: client);
      addTearDown(session.dispose);
      addTearDown(client.dispose);
      await session.restore();
      final action = _Gate();
      addTearDown(action.open);

      final result = _outcome(
        session.runAuthenticated((_) async {
          await action.hold();
          return 'retired-result';
        }),
      );
      await action.entered.future;
      await session.disconnect();
      action.open();

      expect(await result, _cancelled);
      expect(session.hasCredentials, isFalse);
    },
  );

  for (final disconnecting in [false, true]) {
    test(
      'dispose during a pending write ${disconnecting ? 'still drains a prior clear' : 'does not publish or orphan errors'}',
      () async {
        final store = _ControlledStore(_tokens('old'));
        final client = _Client();
        final session = AuthSession(tokenStore: store, client: client);
        addTearDown(session.dispose);
        addTearDown(client.dispose);
        await session.restore();
        final write = _Gate();
        addTearDown(write.open);
        store.beforeWrite = (_) => write.hold();
        var notifications = 0;
        session.addListener(() => notifications++);

        final refreshing = _outcome(session.refreshTokens());
        await write.entered.future;
        final clearing = disconnecting ? _outcome(session.disconnect()) : null;
        final beforeDispose = notifications;
        session.dispose();
        session.dispose();
        write.open();

        expect(await refreshing, _cancelled);
        if (clearing != null) {
          expect(await clearing, isNull);
          expect(store.stored, isNull);
        }
        await Future<void>.delayed(Duration.zero);
        expect(notifications, beforeDispose);
      },
    );
  }
}
