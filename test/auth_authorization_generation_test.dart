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

final class _Gate {
  final entered = Completer<void>();
  final release = Completer<void>();

  Future<void> hold() {
    if (!entered.isCompleted) entered.complete();
    return release.future;
  }

  void open() {
    if (!release.isCompleted) release.complete();
  }
}

/// The shared durable record. Each store client has a separate acknowledged
/// observation, just as independently connected native credential clients do.
final class _Ledger {
  _Ledger(this.tokens);
  AuthTokens? tokens;
  int generation = 7;
  int revision = 30;

  void replace(AuthTokens? value) {
    tokens = value;
    generation++;
    revision++;
  }

  void rotate(AuthTokens value) {
    tokens = value;
    revision++;
  }
}

final class _Store implements AuthorizationTokenStore {
  _Store(this.ledger, this.events);

  final _Ledger ledger;
  final List<String> events;
  int? observedRevision;
  int? _generation;
  Future<void> Function()? beforeRead;
  Future<void> Function()? beforeBegin;
  Future<void> Function()? afterBeginCommit;
  Future<void> Function()? beforeClear;
  Future<void> Function()? afterClearCommit;
  Future<void> Function(AuthTokens)? beforeWrite;
  final written = <AuthTokens>[];
  final readValues = <AuthTokens?>[];

  @override
  int? get authorizationGeneration => _generation;

  void _checkObservation() {
    if (observedRevision != ledger.revision) {
      throw const TokenStoreException(TokenStoreErrorKind.revisionConflict);
    }
  }

  @override
  Future<AuthTokens?> read() async {
    events.add('read:start');
    await beforeRead?.call();
    final tokens = ledger.tokens;
    observedRevision = ledger.revision;
    _generation = ledger.generation;
    events.add('read:ack');
    // Native persistence returns fresh deserialized values on every read.
    final decoded = tokens == null
        ? null
        : AuthTokens.fromJsonString(tokens.toJsonString());
    readValues.add(decoded);
    return decoded;
  }

  @override
  Future<void> observeForReplacement() async {
    observedRevision = ledger.revision;
    _generation = ledger.generation;
    events.add('observe:ack');
  }

  @override
  Future<void> beginReplacement() async {
    events.add('begin:start');
    await beforeBegin?.call();
    _checkObservation();
    ledger.replace(null);
    final revision = ledger.revision;
    final generation = ledger.generation;
    events.add('begin:commit');
    await afterBeginCommit?.call();
    observedRevision = revision;
    _generation = generation;
    events.add('begin:ack');
  }

  @override
  Future<void> write(AuthTokens tokens) async {
    events.add('write:${tokens.accessToken}:start');
    await beforeWrite?.call(tokens);
    _checkObservation();
    ledger.rotate(tokens);
    observedRevision = ledger.revision;
    _generation = ledger.generation;
    written.add(tokens);
    events.add('write:${tokens.accessToken}:ack');
  }

  @override
  Future<void> clear() async {
    events.add('clear:start');
    await beforeClear?.call();
    _checkObservation();
    ledger.replace(null);
    final revision = ledger.revision;
    final generation = ledger.generation;
    events.add('clear:commit');
    await afterClearCommit?.call();
    observedRevision = revision;
    _generation = generation;
    events.add('clear:ack');
  }
}

final class _Client extends Open115Client {
  _Client(this.events)
    : super(
        httpClient: MockClient((_) async {
          throw StateError('Unexpected fixture transport');
        }),
        minRequestInterval: Duration.zero,
      );

  final List<String> events;
  final refreshes = <String>[];
  final exchanges = <String>[];
  final profiles = <String>[];
  Future<AuthTokens> Function(String)? onRefresh;
  Future<AuthTokens> Function(String)? onExchange;
  Future<Cloud115User> Function(String)? onProfile;

  @override
  Future<Open115DeviceCode> authDeviceCode({
    String clientId = 'fixture-client',
    String? codeVerifier,
  }) async {
    events.add('qr:preview');
    return const Open115DeviceCode(
      uid: 'preview',
      time: 1,
      qrCodeContent: 'fixture:preview',
      sign: 'fixture-sign',
      codeVerifier: 'fixture-verifier',
    );
  }

  @override
  Future<AuthTokens> deviceCodeToToken({
    required String uid,
    required String codeVerifier,
  }) async {
    exchanges.add(uid);
    events.add('exchange:$uid');
    return await onExchange?.call(uid) ?? _tokens(uid);
  }

  @override
  Future<AuthTokens> refreshToken(String refreshToken) async {
    refreshes.add(refreshToken);
    events.add('refresh:$refreshToken');
    return await onRefresh?.call(refreshToken) ?? _tokens('rotated');
  }

  @override
  Future<Cloud115User> getUserInfo(String accessToken) async {
    profiles.add(accessToken);
    events.add('profile:$accessToken');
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

Open115DeviceCode _code(String scope) => Open115DeviceCode(
  uid: scope,
  time: 1,
  qrCodeContent: 'fixture:$scope',
  sign: 'fixture-sign',
  codeVerifier: 'fixture-verifier',
);

void main() {
  late _Ledger ledger;
  late List<String> events;
  late _Store store;
  late _Client client;
  late AuthSession session;

  AuthSession coldSession() {
    final coldClient = _Client(events);
    final cold = AuthSession(
      tokenStore: _Store(ledger, events),
      client: coldClient,
    );
    addTearDown(cold.dispose);
    addTearDown(coldClient.dispose);
    return cold;
  }

  setUp(() {
    ledger = _Ledger(_tokens('old'));
    events = [];
    store = _Store(ledger, events);
    client = _Client(events);
    session = AuthSession(tokenStore: store, client: client);
    addTearDown(session.dispose);
    addTearDown(client.dispose);
  });

  test(
    'cold restore and token refresh preserve durable authorization identity',
    () async {
      expect(session.authorizationGeneration, isNull);
      await session.restore();
      expect(session.authorizationGeneration, 7);
      expect(session.sessionEpoch, 0);
      final initialRevision = ledger.revision;
      await session.refreshTokens();
      expect(session.authorizationGeneration, 7);
      expect(ledger.generation, 7);
      expect(ledger.revision, initialRevision + 1);
      expect(session.sessionEpoch, 0);
      final cold = coldSession();
      await cold.restore();
      expect(cold.authorizationGeneration, 7);
      expect(cold.user?.userId, 'user:rotated-access');
      expect(events.where((event) => event.startsWith('begin:')), isEmpty);
    },
  );

  test(
    'opening and cancelling a QR preview does not revoke the connected account',
    () async {
      await session.restore();
      final epoch = session.sessionEpoch;
      final revision = ledger.revision;
      await session.startQrAuth();
      session.cancelAuthorizing();
      expect(session.isConnected, isTrue);
      expect(session.authorizationGeneration, 7);
      expect(session.sessionEpoch, epoch);
      expect(ledger.revision, revision);
      expect(ledger.tokens?.accessToken, 'old-access');
      expect(events.where((event) => event.startsWith('begin:')), isEmpty);
    },
  );

  for (final qr in [false, true]) {
    final operation = qr ? 'confirmed QR exchange' : 'refresh-token import';
    test('$operation waits for durable tombstone ACK before network', () async {
      await session.restore();
      final acknowledgement = _Gate();
      addTearDown(acknowledgement.open);
      store.afterBeginCommit = acknowledgement.hold;
      final replacing = _outcome(
        qr
            ? session.completeQrAuth(_code('new'))
            : session.signInWithTokens(refreshToken: 'new-refresh'),
      );
      await acknowledgement.entered.future;
      expect(ledger.tokens, isNull);
      expect(ledger.generation, 8);
      expect(session.authorizationGeneration, isNull);
      expect(session.hasCredentials, isFalse);
      expect(client.refreshes, isEmpty);
      expect(client.exchanges, isEmpty);
      expect(client.profiles, ['old-access']);
      acknowledgement.open();
      expect(await replacing, isA<Cloud115User>());
      expect(session.authorizationGeneration, 8);
      expect(ledger.generation, 8);
      expect(session.isConnected, isTrue);
      final networkEvent = qr ? 'exchange:new' : 'refresh:new-refresh';
      expect(
        events.indexOf('begin:ack'),
        lessThan(events.indexOf(networkEvent)),
      );
    });
  }

  test(
    'failed tombstone commit prevents login network and exposes no generation',
    () async {
      await session.restore();
      store.beforeBegin = () async {
        throw const TokenStoreException(TokenStoreErrorKind.unavailable);
      };
      final result = await _outcome(
        session.signInWithTokens(refreshToken: 'new-refresh'),
      );
      expect(result, isA<TokenStoreException>());
      expect(client.refreshes, isEmpty);
      expect(client.exchanges, isEmpty);
      expect(ledger.tokens?.accessToken, 'old-access');
      expect(ledger.generation, 7);
      expect(session.authorizationGeneration, isNull);
      expect(session.hasCredentials, isFalse);
      expect(session.isConnected, isFalse);
    },
  );

  for (final lostAck in [false, true]) {
    test(
      '${lostAck ? 'lost tombstone acknowledgement' : 'exchange failure'} cannot cold-restore the old authorization',
      () async {
        await session.restore();
        if (lostAck) {
          store.afterBeginCommit = () async {
            throw const TokenStoreException(TokenStoreErrorKind.invalidData);
          };
        } else {
          client.onExchange = (_) async {
            throw const Open115Exception(
              kind: Open115ErrorKind.network,
              message: 'fixture network',
            );
          };
        }
        final result = await _outcome(session.completeQrAuth(_code('new')));
        expect(
          result,
          lostAck ? isA<TokenStoreException>() : isA<Open115Exception>(),
        );
        expect(ledger.tokens, isNull);
        expect(ledger.generation, 8);
        expect(session.hasCredentials, isFalse);
        expect(session.authorizationGeneration, lostAck ? isNull : 8);
        final cold = coldSession();
        await cold.restore();
        expect(cold.authorizationGeneration, 8);
        expect(cold.hasCredentials, isFalse);
        expect(cold.status, AuthStatus.disconnected);
        if (lostAck) expect(client.exchanges, isEmpty);
      },
    );
  }

  test(
    'logout advances authorization only after durable acknowledgement',
    () async {
      await session.restore();
      final acknowledgement = _Gate();
      addTearDown(acknowledgement.open);
      store.afterClearCommit = acknowledgement.hold;
      final disconnecting = session.disconnect();
      expect(session.authorizationGeneration, isNull);
      expect(session.disconnectPending, isTrue);
      expect(session.hasCredentials, isFalse);
      await acknowledgement.entered.future;
      expect(ledger.generation, 8);
      expect(session.authorizationGeneration, isNull);
      acknowledgement.open();
      await disconnecting;
      expect(session.authorizationGeneration, 8);
      expect(session.disconnectPending, isFalse);
      expect(ledger.tokens, isNull);
    },
  );

  test('failed logout leaves authorization unknown and restore cannot resurrect disk tokens', () async {
    await session.restore();
    store.beforeClear = () async {
      throw const TokenStoreException(TokenStoreErrorKind.unavailable);
    };
    final result = await _outcome(session.disconnect());
    expect(result, isA<TokenStoreException>());
    expect(session.authorizationGeneration, isNull);
    expect(session.disconnectPending, isTrue);
    expect(session.hasCredentials, isFalse);
    expect(ledger.generation, 7);
    final reads = events.where((event) => event == 'read:start').length;
    await session.restore();
    expect(events.where((event) => event == 'read:start').length, reads);
    expect(session.hasCredentials, isFalse);
  });

  test(
    'old authenticated response cannot publish after explicit replacement',
    () async {
      await session.restore();
      final entered = Completer<void>();
      final response = Completer<String>();
      addTearDown(() {
        if (!response.isCompleted) response.complete('old response');
      });
      final old = _outcome(
        session.runAuthenticated((token) {
          expect(token, 'old-access');
          entered.complete();
          return response.future;
        }),
      );
      await entered.future;
      await session.signInWithTokens(
        accessToken: 'new-access',
        refreshToken: 'new-refresh',
      );
      response.complete('old response');
      expect(await old, _cancelled);
      expect(session.authorizationGeneration, 8);
      expect(session.user?.userId, 'user:new-access');
      expect(ledger.tokens?.accessToken, 'new-access');
    },
  );

  test('late old refresh cannot persist over a newer explicit login', () async {
    await session.restore();
    final refresh = _Gate();
    addTearDown(refresh.open);
    client.onRefresh = (_) async {
      await refresh.hold();
      return _tokens('late-old');
    };
    final old = _outcome(session.refreshTokens());
    await refresh.entered.future;
    await session.signInWithTokens(
      accessToken: 'new-access',
      refreshToken: 'new-refresh',
    );
    refresh.open();
    expect(await old, _cancelled);
    expect(ledger.tokens?.accessToken, 'new-access');
    expect(
      store.written.any((tokens) => tokens.accessToken == 'late-old-access'),
      isFalse,
    );
    expect(session.authorizationGeneration, 8);
  });

  test('restoring a different durable generation retires in-flight authenticated results', () async {
    await session.restore();
    final epoch = session.sessionEpoch;
    final response = Completer<String>();
    addTearDown(() {
      if (!response.isCompleted) response.complete('old response');
    });
    final old = _outcome(session.runAuthenticated((_) => response.future));
    ledger.replace(_tokens('external'));
    await session.restore();
    expect(session.sessionEpoch, greaterThan(epoch));
    expect(session.authorizationGeneration, 8);
    response.complete('old response');
    expect(await old, _cancelled);
    expect(session.user?.userId, 'user:external-access');
  });

  test(
    'restoring a different generation prevents an old refresh commit',
    () async {
      await session.restore();
      final refresh = _Gate();
      addTearDown(refresh.open);
      client.onRefresh = (_) async {
        await refresh.hold();
        return _tokens('late-old');
      };
      final old = _outcome(session.refreshTokens());
      await refresh.entered.future;
      ledger.replace(_tokens('external'));
      await session.restore();
      refresh.open();
      expect(await old, _cancelled);
      expect(store.written, isEmpty);
      expect(ledger.tokens?.accessToken, 'external-access');
      expect(session.authorizationGeneration, 8);
    },
  );

  test(
    'same-generation token rotation keeps ordinary authenticated results valid',
    () async {
      await session.restore();
      final epoch = session.sessionEpoch;
      final response = Completer<String>();
      addTearDown(() {
        if (!response.isCompleted) response.complete('authorized result');
      });
      final request = session.runAuthenticated((_) => response.future);
      ledger.rotate(_tokens('newer'));
      await session.restore();
      expect(session.authorizationGeneration, 7);
      expect(session.sessionEpoch, epoch);
      response.complete('authorized result');
      expect(await request, 'authorized result');
      expect(session.user?.userId, 'user:newer-access');
      expect(store.written, isEmpty);
    },
  );

  test('same-generation restore cannot rebase a stale refresh over newer durable tokens', () async {
    await session.restore();
    final epoch = session.sessionEpoch;
    final refresh = _Gate();
    addTearDown(refresh.open);
    client.onRefresh = (_) async {
      await refresh.hold();
      return _tokens('stale-response');
    };
    final refreshing = session.refreshTokens();
    await refresh.entered.future;
    ledger.rotate(_tokens('newer'));
    final revision = ledger.revision;
    await session.restore();
    expect(session.sessionEpoch, epoch);
    refresh.open();
    final result = await refreshing;
    expect(result.accessToken, 'newer-access');
    expect(ledger.tokens?.accessToken, 'newer-access');
    expect(ledger.revision, revision);
    expect(store.written, isEmpty);
    expect(session.authorizationGeneration, 7);
    expect(session.isConnected, isTrue);
  });

  test('newer replacement queued during an old tombstone ACK owns subsequent network', () async {
    await session.restore();
    final acknowledgement = _Gate();
    addTearDown(acknowledgement.open);
    var first = true;
    store.afterBeginCommit = () async {
      if (!first) return;
      first = false;
      await acknowledgement.hold();
    };
    final old = _outcome(session.completeQrAuth(_code('old-candidate')));
    await acknowledgement.entered.future;
    final newer = _outcome(
      session.signInWithTokens(
        accessToken: 'newer-access',
        refreshToken: 'newer-refresh',
      ),
    );
    acknowledgement.open();
    expect(await old, _cancelled);
    expect(await newer, isA<Cloud115User>());
    expect(client.exchanges, isEmpty);
    expect(ledger.generation, 9);
    expect(ledger.tokens?.accessToken, 'newer-access');
    expect(session.authorizationGeneration, 9);
    expect(session.user?.userId, 'user:newer-access');
  });

  test('same-generation reread of equal deserialized tokens preserves a valid refresh', () async {
    final utcTokens = _tokens('old').copyWith(expiresAt: DateTime.utc(2040));
    ledger.tokens = utcTokens;
    await session.restore();
    // A freshly acknowledged server response can retain UTC representation in
    // memory, while the next native JSON read returns its local equivalent.
    client.onRefresh = (_) async => utcTokens;
    await session.refreshTokens();
    expect(ledger.tokens?.expiresAt?.isUtc, isTrue);
    store.written.clear();
    final epoch = session.sessionEpoch;
    final revision = ledger.revision;
    final refresh = _Gate();
    addTearDown(refresh.open);
    client.onRefresh = (_) async {
      await refresh.hold();
      return _tokens('valid-rotation');
    };
    final refreshing = session.refreshTokens();
    await refresh.entered.future;
    await session.restore();
    expect(store.readValues.length, 2);
    expect(identical(store.readValues[0], store.readValues[1]), isFalse);
    expect(
      store.readValues[0]?.toJsonString(),
      store.readValues[1]?.toJsonString(),
    );
    expect(store.readValues[1]?.expiresAt?.isUtc, isFalse);
    expect(
      store.readValues[1]?.expiresAt?.isAtSameMomentAs(utcTokens.expiresAt!),
      isTrue,
    );
    expect(session.sessionEpoch, epoch);
    refresh.open();
    final result = await refreshing;
    expect(result.accessToken, 'valid-rotation-access');
    expect(ledger.tokens?.accessToken, 'valid-rotation-access');
    expect(ledger.revision, revision + 1);
    expect(store.written.length, 1);
    expect(session.authorizationGeneration, 7);
    expect(session.isConnected, isTrue);
  });

  test('acknowledged replacement clears an older unconfirmed logout even when exchange fails', () async {
    await session.restore();
    store.beforeClear = () async {
      throw const TokenStoreException(TokenStoreErrorKind.unavailable);
    };
    expect(await _outcome(session.disconnect()), isA<TokenStoreException>());
    expect(session.disconnectPending, isTrue);
    expect(session.authorizationGeneration, isNull);
    store.beforeClear = null;
    client.onExchange = (_) async {
      throw const Open115Exception(
        kind: Open115ErrorKind.network,
        message: 'fixture network',
      );
    };
    expect(
      await _outcome(session.completeQrAuth(_code('new'))),
      isA<Open115Exception>(),
    );
    expect(ledger.tokens, isNull);
    expect(ledger.generation, 8);
    expect(session.authorizationGeneration, 8);
    expect(session.disconnectPending, isFalse);
    expect(session.hasCredentials, isFalse);
    expect(session.status, AuthStatus.error);
    final reads = store.readValues.length;
    await session.restore();
    expect(store.readValues.length, reads + 1);
    expect(session.status, AuthStatus.disconnected);
    expect(session.authorizationGeneration, 8);
    expect(session.disconnectPending, isFalse);
  });

  test('restored authorization replacement notifies revoked old identity before slow profile network', () async {
    await session.restore();
    final oldEpoch = session.sessionEpoch;
    final profile = _Gate();
    addTearDown(profile.open);
    client.onProfile = (token) async {
      await profile.hold();
      return Cloud115User(userId: 'user:$token', userName: 'fixture');
    };
    final observed = <(int, int?, String?)>[];
    session.addListener(() {
      observed.add((
        session.sessionEpoch,
        session.authorizationGeneration,
        session.user?.userId,
      ));
    });
    ledger.replace(_tokens('external'));
    final restoring = session.restore();
    await profile.entered.future;
    expect(
      observed.any(
        (snapshot) =>
            snapshot.$1 > oldEpoch && snapshot.$2 == 8 && snapshot.$3 == null,
      ),
      isTrue,
    );
    expect(session.user, isNull);
    expect(session.authorizationGeneration, 8);
    expect(session.sessionEpoch, greaterThan(oldEpoch));
    profile.open();
    await restoring;
    expect(session.user?.userId, 'user:external-access');
    expect(session.isConnected, isTrue);
  });

  test('disconnect from restored-generation notification prevents new profile dispatch', () async {
    await session.restore();
    final oldEpoch = session.sessionEpoch;
    Future<Object?>? disconnecting;
    var requested = false;
    session.addListener(() {
      if (!requested &&
          session.authorizationGeneration == 8 &&
          session.sessionEpoch > oldEpoch) {
        requested = true;
        disconnecting = _outcome(session.disconnect());
      }
    });
    ledger.replace(_tokens('external'));
    await session.restore();
    expect(requested, isTrue);
    expect(disconnecting, isNotNull);
    await disconnecting;
    expect(client.profiles, ['old-access']);
    expect(ledger.tokens, isNull);
    expect(ledger.generation, 9);
    expect(session.authorizationGeneration, 9);
    expect(session.status, AuthStatus.disconnected);
    expect(session.hasCredentials, isFalse);
  });
}
