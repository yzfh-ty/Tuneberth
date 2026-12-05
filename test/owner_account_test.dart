import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/core/auth/cloud115_account.dart';
import 'package:tuneberth/core/auth/cloud115_user.dart';
import 'package:tuneberth/core/network/open115_models.dart';
import 'package:tuneberth/core/owner/owner_account.dart';
import 'package:tuneberth/core/owner/owner_client.dart';
import 'package:tuneberth/core/owner/owner_rpc.dart';
import 'package:tuneberth/core/owner/owner_wire.dart';

const _profile = Cloud115User(userId: 'alice', userName: 'Alice');

Map<String, Object?> _user() => {
  'userId': 'alice',
  'userName': 'Alice',
  'avatarUrl': null,
  'vipLevel': '',
  'totalSpaceBytes': 0,
  'usedSpaceBytes': 0,
};

Map<String, Object?> _state({
  int revision = 1,
  int epoch = 1,
  bool connected = true,
  bool pending = false,
  bool disconnecting = false,
  String appId = '1001',
  bool appIdConfirmed = true,
}) => {
  'revision': revision,
  'ownerEpoch': epoch,
  'authorizationGeneration': connected ? 9 : null,
  'status': connected ? 'connected' : 'disconnected',
  'user': connected ? _user() : null,
  'appId': appId,
  'appIdConfirmed': appIdConfirmed,
  'errorMessage': null,
  'isConnected': connected,
  'hasCredentials': connected,
  'disconnectPending': pending,
  'isDisconnecting': disconnecting,
};

final class _PendingCall {
  _PendingCall(this.operation, this.payload);
  final String operation;
  final Map<String, Object?> payload;
  final completion = Completer<Map<String, Object?>>();
}

class _Rpc implements OwnerRpc {
  @override
  String bootId = 'boot-a';
  @override
  bool isClosed = false;
  final controller = StreamController<OwnerRpcEvent>.broadcast(sync: true);
  final pending = <_PendingCall>[];
  final directives = <(String, Map<String, Object?>)>[];
  @override
  Stream<OwnerRpcEvent> get events => controller.stream;
  @override
  void directive(String operation, Map<String, Object?> payload) {
    directives.add((operation, payload));
  }

  @override
  Future<Map<String, Object?>> call(
    String operation,
    Map<String, Object?> payload, {
    void Function(Map<String, Object?> progress)? onProgress,
    bool Function()? isCancelled,
  }) {
    final call = _PendingCall(operation, payload);
    pending.add(call);
    return call.completion.future;
  }

  _PendingCall take(String operation) => pending.firstWhere(
    (call) => call.operation == operation && !call.completion.isCompleted,
  );

  void reply(String operation, Map<String, Object?> state, [Object? value]) {
    take(operation).completion.complete({'state': state, 'value': value});
  }

  void event(Map<String, Object?> state) {
    controller.add(OwnerRpcEvent('account', state));
  }
}

final class _ReadyRpc extends _Rpc implements OwnerRpcReady {
  Completer<void> ready = Completer<void>();
  @override
  Future<void> ensureConnected() async {
    await ready.future;
    bootId = 'ready-boot';
  }
}

final class _WireTransport implements OwnerTransport {
  _WireTransport(this.server);
  final OwnerWireServer server;
  final eventController = StreamController<String>.broadcast(sync: true);
  final disconnectController = StreamController<void>.broadcast(sync: true);
  int attachments = 0;
  @override
  Stream<String> get events => eventController.stream;
  @override
  Stream<void> get disconnects => disconnectController.stream;
  @override
  Future<OwnerHandshake> attach() async {
    attachments++;
    return const OwnerHandshake(
      bootId: 'wire-boot',
      connectionId: 'wire-ui',
      filesPath: '/private/files',
      cachePath: '/private/cache',
    );
  }

  @override
  Future<String> exchange(String frame) => server.exchange('wire-ui', frame);
  @override
  Future<void> detach() => server.detach('wire-ui');
}

Future<void> _initialize(OwnerAccountFacade account, _Rpc rpc) async {
  final initializing = account.initialize();
  rpc.reply('account.snapshot', _state());
  await initializing;
}

OwnerCallContext _context([String connection = 'ui-a']) => OwnerCallContext(
  connectionId: connection,
  requestId: 1,
  isCancelled: () => false,
  progress: (_) {},
);

final class _Account extends ChangeNotifier implements Cloud115Account {
  @override
  AuthStatus status = AuthStatus.connected;
  @override
  Cloud115User? user = _profile;
  @override
  String appId = '1001';
  @override
  String? errorMessage;
  @override
  int sessionEpoch = 1;
  @override
  int? authorizationGeneration = 9;
  @override
  bool hasCredentials = true;
  @override
  bool disconnectPending = false;
  @override
  bool isDisconnecting = false;
  @override
  bool get isConnected => status == AuthStatus.connected && hasCredentials;

  Completer<void>? restoreGate;
  Completer<void>? disconnectGate;
  Completer<void>? signInGate;
  Completer<Open115DeviceCode>? qrGate;
  Completer<Open115QrStatus>? pollGate;
  int disconnectCalls = 0;
  int startQrCalls = 0;
  int signInCalls = 0;
  Open115DeviceCode? lastPolled;
  Open115DeviceCode? lastCompleted;
  @override
  void setAppId(String value) {
    appId = value;
    notifyListeners();
  }

  @override
  Future<void> restore() async {
    final epoch = sessionEpoch;
    status = AuthStatus.restoring;
    notifyListeners();
    await restoreGate?.future;
    if (epoch != sessionEpoch) throw const OwnerUnavailableException();
    status = hasCredentials ? AuthStatus.connected : AuthStatus.disconnected;
    notifyListeners();
  }

  @override
  Future<Open115DeviceCode> startQrAuth({String? appIdOverride}) async {
    startQrCalls++;
    status = AuthStatus.authorizing;
    notifyListeners();
    return qrGate?.future ??
        Open115DeviceCode(
          uid: 'qr-$startQrCalls',
          time: 123,
          qrCodeContent: 'https://example.invalid/qr',
          sign: 'owner-sign',
          codeVerifier: 'owner-pkce-verifier',
        );
  }

  @override
  Future<Open115QrStatus> pollQrStatus(Open115DeviceCode deviceCode) async {
    lastPolled = deviceCode;
    return pollGate?.future ?? Open115QrStatus.fromCode(2);
  }

  @override
  Future<Cloud115User> completeQrAuth(Open115DeviceCode deviceCode) {
    lastCompleted = deviceCode;
    return signInWithTokens(refreshToken: 'from-qr');
  }

  @override
  Future<Cloud115User> signInWithTokens({
    String accessToken = '',
    required String refreshToken,
  }) async {
    signInCalls++;
    final epoch = ++sessionEpoch;
    status = AuthStatus.authorizing;
    user = null;
    hasCredentials = false;
    authorizationGeneration = null;
    notifyListeners();
    await signInGate?.future;
    if (epoch != sessionEpoch) throw const OwnerUnavailableException();
    user = _profile;
    hasCredentials = true;
    authorizationGeneration = 10;
    status = AuthStatus.connected;
    notifyListeners();
    return _profile;
  }

  @override
  void cancelAuthorizing() {
    if (status == AuthStatus.authorizing) {
      status = hasCredentials ? AuthStatus.connected : AuthStatus.disconnected;
      notifyListeners();
    }
  }

  @override
  Future<void> disconnect() async {
    disconnectCalls++;
    final epoch = ++sessionEpoch;
    user = null;
    hasCredentials = false;
    authorizationGeneration = null;
    status = AuthStatus.disconnected;
    disconnectPending = true;
    isDisconnecting = true;
    notifyListeners();
    await disconnectGate?.future;
    if (epoch != sessionEpoch) throw const OwnerUnavailableException();
    disconnectPending = false;
    isDisconnecting = false;
    notifyListeners();
  }
}

void main() {
  group('account facade', () {
    late _Rpc rpc;
    late OwnerAccountFacade account;
    setUp(() {
      rpc = _Rpc();
      account = OwnerAccountFacade(rpc: rpc);
    });
    tearDown(() async {
      await account.close();
      await rpc.controller.close();
    });

    test(
      'logout revokes synchronously and its ACK confirms the same UI epoch',
      () async {
        await _initialize(account, rpc);
        final before = account.sessionEpoch;
        final disconnecting = account.disconnect();
        final acceptedEpoch = account.sessionEpoch;
        expect(acceptedEpoch, greaterThan(before));
        expect(account.isConnected, isFalse);
        expect(account.hasCredentials, isFalse);
        expect(account.user, isNull);
        expect(account.authorizationGeneration, isNull);
        expect(account.disconnectPending, isTrue);
        expect(account.isDisconnecting, isTrue);
        rpc.event(_state(revision: 2));
        expect(account.isConnected, isFalse);
        final acknowledged = _state(revision: 3, epoch: 2, connected: false);
        rpc.event(acknowledged);
        rpc.reply('account.disconnect', acknowledged);
        await disconnecting;
        expect(account.sessionEpoch, acceptedEpoch);
        expect(account.disconnectPending, isFalse);
        expect(account.isDisconnecting, isFalse);
        rpc.event(_state(revision: 1));
        expect(account.isConnected, isFalse);
      },
    );

    test(
      'lost revoke ACK keeps a fence until an explicit retry confirms it',
      () async {
        await _initialize(account, rpc);
        final disconnecting = account.disconnect();
        final rejected = expectLater(
          disconnecting,
          throwsA(isA<OwnerUnavailableException>()),
        );
        rpc
            .take('account.disconnect')
            .completion
            .completeError(const OwnerUnavailableException());
        await rejected;
        rpc.event(_state(revision: 20, epoch: 2));
        expect(account.hasCredentials, isFalse);
        expect(account.disconnectPending, isTrue);
        await account.restore();
        expect(
          rpc.pending.where((call) => call.operation == 'account.restore'),
          isEmpty,
        );
        final retry = account.disconnect();
        rpc.reply(
          'account.disconnect',
          _state(revision: 21, epoch: 3, connected: false),
        );
        await retry;
        expect(account.disconnectPending, isFalse);
        expect(account.hasCredentials, isFalse);
      },
    );

    test('a late sign-in reply cannot undo a newer local revoke', () async {
      await _initialize(account, rpc);
      final signingIn = account.signInWithTokens(refreshToken: 'input-token');
      final stale = expectLater(
        signingIn,
        throwsA(isA<OwnerUnavailableException>()),
      );
      final disconnecting = account.disconnect();
      rpc.reply('account.signIn', _state(revision: 4, epoch: 2), _user());
      await stale;
      expect(account.hasCredentials, isFalse);
      rpc.reply(
        'account.disconnect',
        _state(revision: 5, epoch: 3, connected: false),
      );
      await disconnecting;
      expect(account.hasCredentials, isFalse);
    });

    test(
      'boot changes revoke old state and map reset owner epochs monotonically',
      () async {
        await _initialize(account, rpc);
        rpc.event(_state(revision: 8, epoch: 42));
        final previousEpoch = account.sessionEpoch;
        rpc.bootId = 'boot-b';
        rpc.event(_state(revision: 0, epoch: 0));
        expect(account.isConnected, isFalse);
        expect(account.sessionEpoch, greaterThan(previousEpoch));
        final recovery = account.initialize();
        rpc.reply('account.snapshot', _state(revision: 1, epoch: 0));
        await recovery;
        expect(account.isConnected, isTrue);
        expect(account.sessionEpoch, greaterThan(previousEpoch));
      },
    );

    test(
      'AppID is a synchronous directive followed by a durable confirmation',
      () async {
        await _initialize(account, rpc);
        account.setAppId(' 2002 ');
        expect(account.appId, '2002');
        expect(account.appIdConfirmed, isFalse);
        expect(rpc.directives.single.$1, 'account.setAppId');
        expect(rpc.directives.single.$2, {'value': '2002'});
        final saving = account.saveAppId('2002');
        rpc.reply('account.setAppId', _state(revision: 2, appId: '2002'));
        await saving;
        expect(account.appIdConfirmed, isTrue);
        expect(account.appId, '2002');
      },
    );

    test(
      'unsafe or malformed event state never grants account authority',
      () async {
        await _initialize(account, rpc);
        rpc.event(_state(revision: 2)..['disconnectPending'] = true);
        expect(account.hasCredentials, isFalse);
        expect(account.errorMessage, isNot(contains('token')));
        final recovery = account.initialize();
        rpc.reply(
          'account.snapshot',
          _state(revision: 3)
            ..['errorMessage'] = 'private refresh-token detail',
        );
        await recovery;
        expect(account.errorMessage, '115 账号操作未能确认，请重试。');
      },
    );

    test('closing only removes the account subscription', () async {
      await _initialize(account, rpc);
      await account.close();
      rpc.event(_state(revision: 4, epoch: 4));
      expect(rpc.isClosed, isFalse);
      expect(rpc.pending, hasLength(1));
      expect(account.user, isNull);
      expect(account.authorizationGeneration, isNull);
      expect(account.hasCredentials, isFalse);
    });

    test(
      'first request obtains its real boot identity before fencing the reply',
      () async {
        final readyRpc = _ReadyRpc()..bootId = '';
        final readyAccount = OwnerAccountFacade(rpc: readyRpc);
        addTearDown(readyAccount.close);
        addTearDown(readyRpc.controller.close);
        final initializing = readyAccount.initialize();
        expect(readyRpc.pending, isEmpty);
        readyRpc.ready.complete();
        await Future<void>.delayed(Duration.zero);
        readyRpc.reply('account.snapshot', _state());
        await initializing;
        expect(readyAccount.isConnected, isTrue);
      },
    );

    test(
      'a failed connection preparation revokes an earlier safe projection',
      () async {
        final readyRpc = _ReadyRpc();
        final readyAccount = OwnerAccountFacade(rpc: readyRpc);
        addTearDown(readyAccount.close);
        addTearDown(readyRpc.controller.close);
        readyRpc.event(_state());
        expect(readyAccount.isConnected, isTrue);
        final initializing = readyAccount.initialize();
        final failed = expectLater(
          initializing,
          throwsA(isA<OwnerUnavailableException>()),
        );
        readyRpc.ready.completeError(const OwnerUnavailableException());
        await failed;
        expect(readyAccount.isConnected, isFalse);
        expect(readyAccount.hasCredentials, isFalse);
      },
    );

    test(
      'a higher revision cannot roll back the owner epoch within one boot',
      () async {
        await _initialize(account, rpc);
        rpc.event(_state(revision: 5, epoch: 10));
        rpc.event(_state(revision: 6, epoch: 9));
        expect(account.hasCredentials, isFalse);
        expect(account.status, AuthStatus.error);
      },
    );

    test(
      'an older AppID confirmation cannot claim the newer candidate was saved',
      () async {
        await _initialize(account, rpc);
        final first = account.saveAppId('2002');
        final stale = expectLater(
          first,
          throwsA(isA<OwnerUnavailableException>()),
        );
        final firstCall = rpc.take('account.setAppId');
        final second = account.saveAppId('3003');
        final secondCall = rpc.pending.last;
        secondCall.completion.complete({
          'state': _state(revision: 3, appId: '3003'),
          'value': null,
        });
        await second;
        firstCall.completion.complete({
          'state': _state(revision: 2, appId: '2002'),
          'value': null,
        });
        await stale;
        expect(account.appId, '3003');
        expect(account.appIdConfirmed, isTrue);
        expect(account.errorMessage, isNull);
      },
    );
  });

  group('account handler', () {
    late _Account account;
    late OwnerAccountHandler handler;
    late List<OwnerRpcEvent> events;
    late Future<void> Function(String) save;
    setUp(() {
      account = _Account();
      events = [];
      save = (_) async {};
      handler = OwnerAccountHandler(
        account: account,
        saveAppId: (value) => save(value),
        emitEvent: events.add,
      );
    });
    tearDown(() {
      handler.close();
      account.dispose();
    });

    test('held AppID persistence blocks authorization while logout starts immediately', () async {
      final gate = Completer<void>();
      save = (_) => gate.future;
      final setting = handler.handle('account.setAppId', {
        'value': '2002',
      }, _context());
      final qr = handler.handle('account.startQr', {}, _context());
      final stale = expectLater(qr, throwsA(isA<OwnerUnavailableException>()));
      final disconnecting = handler.handle(
        'account.disconnect',
        {},
        _context(),
      );
      expect(account.disconnectCalls, 1);
      expect(account.startQrCalls, 0);
      await disconnecting;
      gate.complete();
      await setting;
      await stale;
      expect(account.startQrCalls, 0);
      expect(
        events.any((event) => event.payload['appIdConfirmed'] == false),
        isTrue,
      );
    });

    test(
      'failed settings cannot silently authorize and can be explicitly retried',
      () async {
        var fail = true;
        save = (_) async {
          if (fail) throw StateError('private store path and secret');
        };
        await expectLater(
          handler.handle('account.setAppId', {'value': '2002'}, _context()),
          throwsA(isA<OwnerUnavailableException>()),
        );
        await expectLater(
          handler.handle('account.signIn', {
            'accessToken': '',
            'refreshToken': 'input-token',
          }, _context()),
          throwsA(isA<OwnerUnavailableException>()),
        );
        expect(account.signInCalls, 0);
        expect(events.last.payload['appIdConfirmed'], isFalse);
        expect(events.last.payload['errorMessage'], '115 AppID 尚未确认保存，请重试。');
        fail = false;
        await handler.handle('account.setAppId', {'value': '2002'}, _context());
        await handler.handle('account.signIn', {
          'accessToken': '',
          'refreshToken': 'input-token',
        }, _context());
        expect(account.signInCalls, 1);
        expect(events.last.payload['appIdConfirmed'], isTrue);
      },
    );

    test('a long restore never serializes a later revoke behind its network Future', () async {
      account.restoreGate = Completer<void>();
      final restoring = handler.handle('account.restore', {}, _context());
      final stale = expectLater(
        restoring,
        throwsA(isA<OwnerUnavailableException>()),
      );
      await handler.handle('account.disconnect', {}, _context());
      expect(account.disconnectCalls, 1);
      expect(account.hasCredentials, isFalse);
      account.restoreGate!.complete();
      await stale;
    });

    test('QR replies keep PKCE owner-side and bind the challenge to its connection', () async {
      final start = await handler.handle('account.startQr', {}, _context());
      final code = start['value'] as Map;
      expect(code.keys, unorderedEquals(['uid', 'time', 'qrCodeContent']));
      expect(code.toString(), isNot(contains('owner-pkce')));
      await expectLater(
        Future.sync(
          () => handler.handle('account.pollQr', {
            'uid': code['uid'],
          }, _context('ui-b')),
        ),
        throwsA(isA<OwnerProtocolException>()),
      );
      await handler.handle('account.pollQr', {'uid': code['uid']}, _context());
      expect(account.lastPolled!.codeVerifier, 'owner-pkce-verifier');
      await handler.handle('account.completeQr', {
        'uid': code['uid'],
      }, _context());
      expect(account.lastCompleted!.sign, 'owner-sign');
      expect(account.lastCompleted!.codeVerifier, 'owner-pkce-verifier');
    });

    test(
      'cancel or detach invalidates a held QR operation and its challenge',
      () async {
        account.qrGate = Completer<Open115DeviceCode>();
        final starting = handler.handle('account.startQr', {}, _context());
        final stale = expectLater(
          starting,
          throwsA(isA<OwnerUnavailableException>()),
        );
        await Future<void>.delayed(Duration.zero);
        await handler.handle('account.cancelAuthorizing', {}, _context());
        account.qrGate!.complete(
          const Open115DeviceCode(
            uid: 'late',
            time: 1,
            qrCodeContent: 'qr',
            sign: 'sign',
            codeVerifier: 'verifier',
          ),
        );
        await stale;
        account.qrGate = null;
        final start = await handler.handle('account.startQr', {}, _context());
        handler.detach('ui-a');
        await expectLater(
          Future.sync(
            () => handler.handle('account.completeQr', {
              'uid': (start['value'] as Map)['uid'],
            }, _context()),
          ),
          throwsA(isA<OwnerProtocolException>()),
        );
      },
    );

    test(
      'separate UI QR challenges coexist until an authority replacement',
      () async {
        final first = await handler.handle(
          'account.startQr',
          {},
          _context('ui-a'),
        );
        final second = await handler.handle(
          'account.startQr',
          {},
          _context('ui-b'),
        );
        final firstUid = (first['value'] as Map)['uid'];
        final secondUid = (second['value'] as Map)['uid'];
        await handler.handle('account.pollQr', {
          'uid': firstUid,
        }, _context('ui-a'));
        await handler.handle('account.pollQr', {
          'uid': secondUid,
        }, _context('ui-b'));
        await handler.handle('account.completeQr', {
          'uid': firstUid,
        }, _context('ui-a'));
        await expectLater(
          Future.sync(
            () => handler.handle('account.pollQr', {
              'uid': secondUid,
            }, _context('ui-b')),
          ),
          throwsA(isA<OwnerProtocolException>()),
        );
      },
    );

    test(
      'detach while QR creation is pending cannot install a late challenge',
      () async {
        account.qrGate = Completer<Open115DeviceCode>();
        final starting = handler.handle('account.startQr', {}, _context());
        final stale = expectLater(
          starting,
          throwsA(isA<OwnerUnavailableException>()),
        );
        await Future<void>.delayed(Duration.zero);
        handler.detach('ui-a');
        account.qrGate!.complete(
          const Open115DeviceCode(
            uid: 'late',
            time: 1,
            qrCodeContent: 'qr',
            sign: 'sign',
            codeVerifier: 'verifier',
          ),
        );
        await stale;
      },
    );

    test(
      'snapshots redact raw failures and reject extra fields before executing',
      () async {
        account.errorMessage = 'private OAuth header and URL';
        account.notifyListeners();
        final reply = await handler.handle('account.snapshot', {}, _context());
        expect((reply['state'] as Map)['errorMessage'], '115 账号操作未能确认，请重试。');
        expect(reply.toString(), isNot(contains('OAuth')));
        await expectLater(
          Future.sync(
            () => handler.handle('account.disconnect', {
              'unexpected': 'input-token',
            }, _context()),
          ),
          throwsA(isA<OwnerProtocolException>()),
        );
        expect(account.disconnectCalls, 0);
      },
    );
  });

  test(
    'real RPC framing keeps a held AppID directive from blocking logout',
    () async {
      final account = _Account();
      final saveGate = Completer<void>();
      late OwnerAccountHandler handler;
      late _WireTransport transport;
      final server = OwnerWireServer(
        bootId: 'wire-boot',
        dispatch: (operation, payload, context) =>
            handler.handle(operation, payload, context),
        sendEvent: (_, frame) => transport.eventController.add(frame),
      );
      transport = _WireTransport(server);
      handler = OwnerAccountHandler(
        account: account,
        saveAppId: (_) => saveGate.future,
        emitEvent: server.emit,
      );
      final client = OwnerClient(transport: transport);
      final facade = OwnerAccountFacade(rpc: client);
      try {
        await facade.initialize();
        expect(facade.isConnected, isTrue);
        facade.setAppId('2002');
        await Future<void>.delayed(Duration.zero);
        expect(account.appId, '2002');
        expect(saveGate.isCompleted, isFalse);
        final disconnecting = facade.disconnect();
        final epoch = facade.sessionEpoch;
        expect(facade.hasCredentials, isFalse);
        await disconnecting.timeout(const Duration(seconds: 2));
        expect(account.disconnectCalls, 1);
        expect(facade.disconnectPending, isFalse);
        expect(facade.sessionEpoch, epoch);
        saveGate.complete();
        await facade.saveAppId('2002');
        expect(facade.appIdConfirmed, isTrue);
        expect(facade.hasCredentials, isFalse);
        expect(transport.attachments, 1);
      } finally {
        if (!saveGate.isCompleted) saveGate.complete();
        await facade.close();
        await client.close();
        handler.close();
        await server.close();
        await transport.eventController.close();
        await transport.disconnectController.close();
        account.dispose();
      }
    },
  );
}
