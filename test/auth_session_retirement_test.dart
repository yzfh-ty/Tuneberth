import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:tuneberth/app/app_account_commands.dart';
import 'package:tuneberth/core/auth/auth_session.dart';
import 'package:tuneberth/core/auth/auth_tokens.dart';
import 'package:tuneberth/core/auth/cloud115_user.dart';
import 'package:tuneberth/core/auth/token_store.dart';
import 'package:tuneberth/core/network/open115_client.dart';
import 'package:tuneberth/core/network/open115_exception.dart';

AuthTokens _tokens(String scope) =>
    AuthTokens(accessToken: '$scope-access', refreshToken: '$scope-refresh');

final class _Gate {
  final entered = Completer<void>();
  final _released = Completer<void>();
  Future<void> hold() {
    if (!entered.isCompleted) entered.complete();
    return _released.future;
  }

  void open() {
    if (!_released.isCompleted) _released.complete();
  }
}

final class _Store implements TokenStore {
  _Store(this.tokens);
  AuthTokens? tokens;
  final events = <String>[];
  _Gate? reading;
  _Gate? writing;
  _Gate? clearing;
  bool failRead = false;
  bool loseWriteAck = false;

  @override
  Future<AuthTokens?> read() async {
    events.add('read:start');
    await reading?.hold();
    if (failRead) {
      throw const TokenStoreException(TokenStoreErrorKind.unavailable);
    }
    events.add('read:ack');
    return tokens;
  }

  @override
  Future<void> write(AuthTokens value) async {
    events.add('write:start');
    tokens = value;
    events.add('write:commit');
    await writing?.hold();
    if (loseWriteAck) {
      throw const TokenStoreException(TokenStoreErrorKind.unavailable);
    }
    events.add('write:ack');
  }

  @override
  Future<void> clear() async {
    events.add('clear:start');
    tokens = null;
    await clearing?.hold();
    events.add('clear:ack');
  }
}

final class _Client extends Open115Client {
  _Client()
    : super(
        httpClient: MockClient((_) async {
          throw StateError('Unexpected fixture request');
        }),
        minRequestInterval: Duration.zero,
      );

  final refreshes = <String>[];
  final profiles = <String>[];
  Future<AuthTokens> Function(String)? onRefresh;
  Future<Cloud115User> Function(String)? onProfile;

  @override
  Future<AuthTokens> refreshToken(String refreshToken) {
    refreshes.add(refreshToken);
    return onRefresh?.call(refreshToken) ?? Future.value(_tokens('rotated'));
  }

  @override
  Future<Cloud115User> getUserInfo(String accessToken) {
    profiles.add(accessToken);
    return onProfile?.call(accessToken) ??
        Future.value(Cloud115User(userId: accessToken, userName: 'Fixture'));
  }
}

void main() {
  late _Store store;
  late _Client client;
  late AuthSession session;
  late AppAccountCommands commands;

  setUp(() {
    store = _Store(_tokens('initial'));
    client = _Client();
    session = AuthSession(tokenStore: store, client: client);
    commands = AppAccountCommands(account: session);
  });

  tearDown(() async {
    store.reading?.open();
    store.writing?.open();
    store.clearing?.open();
    try {
      await session.drainForRetirement();
    } catch (_) {
      // Tests explicitly retain store failures; cleanup must not replay them.
    }
    session.dispose();
    client.dispose();
  });

  test('cold restore drains store read and later profile across retirement without logout', () async {
    final reading = store.reading = _Gate();
    final profile = _Gate();
    addTearDown(profile.open);
    client.onProfile = (token) async {
      await profile.hold();
      return Cloud115User(userId: token, userName: 'Restored');
    };
    // Composition's cold restore is raw work, not a public view command.
    final restoring = session.restore();
    await reading.entered.future;
    commands.beginRetirement();
    var drained = false;
    final draining = session.drainForRetirement();
    unawaited(draining.then((_) => drained = true));
    await commands.drainAccepted();
    await Future<void>.delayed(Duration.zero);
    expect(drained, isFalse);
    reading.open();
    await profile.entered.future;
    expect(drained, isFalse);
    expect(store.events, ['read:start', 'read:ack']);
    profile.open();
    await restoring;
    await draining;
    expect(session.isConnected, isTrue);
    expect(store.tokens?.accessToken, 'initial-access');
    expect(store.events.where((event) => event.startsWith('clear:')), isEmpty);
  });

  test('refresh waits actual committed token store acknowledgement across retirement', () async {
    await session.restore();
    store.events.clear();
    final response = _Gate();
    final writing = store.writing = _Gate();
    addTearDown(response.open);
    client.onRefresh = (_) async {
      await response.hold();
      return _tokens('rotated');
    };
    final refreshing = session.refreshTokens();
    await response.entered.future;
    commands.beginRetirement();
    var drained = false;
    final draining = session.drainForRetirement();
    unawaited(draining.then((_) => drained = true));
    response.open();
    await writing.entered.future;
    await Future<void>.delayed(Duration.zero);
    expect(drained, isFalse);
    expect(store.tokens?.accessToken, 'rotated-access');
    expect(store.events, ['write:start', 'write:commit']);
    writing.open();
    expect((await refreshing).accessToken, 'rotated-access');
    await draining;
    expect(client.refreshes, ['initial-refresh']);
    expect(store.events, ['write:start', 'write:commit', 'write:ack']);
    expect(session.hasCredentials, isTrue);
  });

  test('accepted authenticated work can append refresh and persistence while drain waits', () async {
    await session.restore();
    final action = _Gate();
    final writing = store.writing = _Gate();
    addTearDown(action.open);
    var attempts = 0;
    final requesting = session.runAuthenticated((token) async {
      attempts++;
      if (attempts == 1) {
        await action.hold();
        throw const Open115Exception(
          kind: Open115ErrorKind.authExpired,
          message: 'Fixture expired access',
          code: 40100001,
        );
      }
      return token;
    });
    await action.entered.future;
    commands.beginRetirement();
    var drained = false;
    final draining = session.drainForRetirement();
    unawaited(draining.then((_) => drained = true));
    action.open();
    await writing.entered.future;
    expect(drained, isFalse);
    writing.open();
    expect(await requesting, 'rotated-access');
    await draining;
    expect(attempts, 2);
    expect(client.refreshes, ['initial-refresh']);
    expect(
      store.events.where((event) => event == 'write:commit'),
      hasLength(1),
    );
  });

  test('superseded refresh remains tracked after a replacement clears inflight pointer', () async {
    await session.restore();
    final response = _Gate();
    addTearDown(response.open);
    client.onRefresh = (_) async {
      await response.hold();
      return _tokens('late');
    };
    final refreshing = session.refreshTokens();
    final cancelled = expectLater(
      refreshing,
      throwsA(
        isA<Open115Exception>().having(
          (error) => error.kind,
          'kind',
          Open115ErrorKind.cancelled,
        ),
      ),
    );
    await response.entered.future;
    await commands.signInWithTokens(
      accessToken: 'replacement-access',
      refreshToken: 'replacement-refresh',
    );
    commands.beginRetirement();
    var drained = false;
    final draining = session.drainForRetirement();
    unawaited(draining.then((_) => drained = true));
    await Future<void>.delayed(Duration.zero);
    expect(drained, isFalse);
    response.open();
    await cancelled;
    await draining;
    expect(store.tokens?.accessToken, 'replacement-access');
    expect(
      store.events.where((event) => event == 'write:commit'),
      hasLength(1),
    );
  });

  test('accepted disconnect waits exact clear ACK and retirement does not clear twice', () async {
    await session.restore();
    final clearing = store.clearing = _Gate();
    final disconnecting = commands.disconnect();
    await clearing.entered.future;
    commands.beginRetirement();
    var drained = false;
    final draining = session.drainForRetirement();
    unawaited(draining.then((_) => drained = true));
    final commandDrain = commands.drainAccepted();
    await expectLater(commands.disconnect(), throwsStateError);
    commands.cancelAuthorizing();
    await Future<void>.delayed(Duration.zero);
    expect(drained, isFalse);
    expect(session.disconnectPending, isTrue);
    clearing.open();
    await disconnecting;
    await commandDrain;
    await draining;
    expect(store.tokens, isNull);
    expect(store.events.where((event) => event == 'clear:start'), hasLength(1));
    expect(session.disconnectPending, isFalse);
  });

  test('lost token write ACK remains visible to drain without automatic replay', () async {
    store.loseWriteAck = true;
    final connecting = commands.signInWithTokens(
      accessToken: 'committed-access',
      refreshToken: 'committed-refresh',
    );
    await expectLater(connecting, throwsA(isA<TokenStoreException>()));
    commands.beginRetirement();
    await commands.drainAccepted();
    await expectLater(
      session.drainForRetirement(),
      throwsA(isA<TokenStoreException>()),
    );
    await expectLater(
      session.drainForRetirement(),
      throwsA(isA<TokenStoreException>()),
    );
    expect(store.tokens?.accessToken, 'committed-access');
    expect(store.events, ['write:start', 'write:commit']);
    expect(client.profiles, isEmpty);

    // A separately explicit read can confirm durable state; retirement itself
    // neither retries the uncertain write nor erases the committed credentials.
    store.loseWriteAck = false;
    await session.restore();
    await session.drainForRetirement();
    expect(session.isConnected, isTrue);
    expect(store.events.where((event) => event == 'write:start'), hasLength(1));
    expect(store.events.where((event) => event == 'clear:start'), isEmpty);
  });

  test(
    'restore caught store failure is not hidden by successful persistence tail',
    () async {
      store.failRead = true;
      await session.restore();
      expect(session.status, AuthStatus.error);
      await expectLater(
        session.drainForRetirement(),
        throwsA(isA<TokenStoreException>()),
      );
      expect(store.events, ['read:start']);
      expect(store.tokens?.accessToken, 'initial-access');
    },
  );

  test('refresh installs its single-flight identity before client callback reentry', () async {
    await session.restore();
    final response = _Gate();
    addTearDown(response.open);
    Future<AuthTokens>? nested;
    client.onRefresh = (_) {
      nested = session.refreshTokens();
      return response.hold().then((_) => _tokens('rotated'));
    };
    final first = session.refreshTokens();
    expect(nested, same(first));
    expect(client.refreshes, ['initial-refresh']);
    response.open();
    await first;
    await session.drainForRetirement();
    expect(store.tokens?.accessToken, 'rotated-access');
  });
}
