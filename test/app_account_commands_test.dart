import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/app/app_account_commands.dart';
import 'package:tuneberth/core/auth/cloud115_account.dart';
import 'package:tuneberth/core/auth/cloud115_user.dart';
import 'package:tuneberth/core/network/open115_models.dart';
import 'package:tuneberth/core/owner/owner_account.dart';
import 'package:tuneberth/core/owner/owner_rpc.dart';

const _device = Open115DeviceCode(
  uid: 'fixture-device',
  time: 1,
  qrCodeContent: 'fixture:qr',
  sign: 'fixture-sign',
  codeVerifier: 'fixture-verifier',
);
const _user = Cloud115User(userId: 'fixture-user', userName: 'Fixture');

final class _Account extends ChangeNotifier implements Cloud115Account {
  final calls = <String>[];
  Completer<void>? gate;
  void Function()? onSetAppId;

  @override
  AuthStatus status = AuthStatus.connected;
  @override
  Cloud115User? user = _user;
  @override
  String appId = 'initial-app';
  @override
  String? errorMessage;
  @override
  int sessionEpoch = 7;
  @override
  int? authorizationGeneration = 11;
  @override
  bool hasCredentials = true;
  @override
  bool disconnectPending = false;
  @override
  bool isDisconnecting = false;
  @override
  bool get isConnected => status == AuthStatus.connected && hasCredentials;

  Future<void> _command(String name) {
    calls.add(name);
    return gate?.future ?? Future.value();
  }

  @override
  void setAppId(String value) {
    calls.add('setAppId:$value');
    appId = value;
    onSetAppId?.call();
    notifyListeners();
  }

  @override
  Future<void> restore() => _command('restore');
  @override
  Future<Open115DeviceCode> startQrAuth({String? appIdOverride}) async {
    await _command('startQr:$appIdOverride');
    return _device;
  }

  @override
  Future<Open115QrStatus> pollQrStatus(Open115DeviceCode deviceCode) async {
    await _command('pollQr');
    return const Open115QrStatus(
      statusCode: 2,
      kind: Open115QrStatusKind.confirmed,
    );
  }

  @override
  Future<Cloud115User> completeQrAuth(Open115DeviceCode deviceCode) async {
    await _command('completeQr');
    return _user;
  }

  @override
  Future<Cloud115User> signInWithTokens({
    String accessToken = '',
    required String refreshToken,
  }) async {
    await _command('signIn');
    return _user;
  }

  @override
  void cancelAuthorizing() => calls.add('cancelAuthorizing');
  @override
  Future<void> disconnect() => _command('disconnect');
}

final class _Rpc implements OwnerRpc {
  final controller = StreamController<OwnerRpcEvent>.broadcast(sync: true);
  final directives = <(String, Map<String, Object?>)>[];
  final saveEntered = Completer<void>();
  final saveReply = Completer<Map<String, Object?>>();
  int calls = 0;

  @override
  String get bootId => 'fixture-owner';
  @override
  bool get isClosed => false;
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
    expect(operation, 'account.setAppId');
    expect(payload, {'value': '12345'});
    calls++;
    if (!saveEntered.isCompleted) saveEntered.complete();
    return saveReply.future;
  }
}

Map<String, Object?> _ownerReply() => {
  'state': {
    'revision': 1,
    'ownerEpoch': 0,
    'authorizationGeneration': null,
    'status': 'disconnected',
    'user': null,
    'appId': '12345',
    'appIdConfirmed': true,
    'errorMessage': null,
    'isConnected': false,
    'hasCredentials': false,
    'disconnectPending': false,
    'isDisconnecting': false,
  },
  'value': null,
};

void main() {
  test(
    'retirement is pure and all new commands reject while cancel is safe',
    () async {
      final raw = _Account();
      addTearDown(raw.dispose);
      var saves = 0;
      final commands = AppAccountCommands(
        account: raw,
        saveAppId: (_) async => saves++,
      );
      var notifications = 0;
      void listener() => notifications++;
      commands.addListener(listener);
      commands.beginRetirement();
      commands.beginRetirement();
      expect(raw.calls, isEmpty);
      expect(notifications, 0);
      expect(() => commands.setAppId('late'), throwsStateError);
      await expectLater(commands.restore(), throwsStateError);
      await expectLater(commands.startQrAuth(), throwsStateError);
      await expectLater(commands.pollQrStatus(_device), throwsStateError);
      await expectLater(commands.completeQrAuth(_device), throwsStateError);
      await expectLater(
        commands.signInWithTokens(refreshToken: 'fixture-refresh'),
        throwsStateError,
      );
      await expectLater(commands.disconnect(), throwsStateError);
      await expectLater(commands.saveAppId('late'), throwsStateError);
      commands.cancelAuthorizing();
      commands.removeListener(listener);
      await commands.drainAccepted();
      expect(raw.calls, isEmpty);
      expect(saves, 0);
      expect(commands.user, same(_user));
      expect(commands.hasCredentials, isTrue);
      expect(commands.authorizationGeneration, 11);
    },
  );

  test(
    'setAppId is immediate and registered before synchronous retirement',
    () async {
      final raw = _Account();
      addTearDown(raw.dispose);
      final commands = AppAccountCommands(account: raw);
      Future<void>? draining;
      var completed = false;
      raw.onSetAppId = () {
        expect(raw.appId, 'next-app');
        commands.beginRetirement();
        draining = commands.drainAccepted();
        unawaited(draining!.then((_) => completed = true));
        expect(completed, isFalse);
        commands.cancelAuthorizing();
      };
      commands.setAppId('next-app');
      expect(raw.calls, ['setAppId:next-app']);
      expect(commands.appId, 'next-app');
      await draining;
      expect(completed, isTrue);
    },
  );

  final actions = <String, Future<Object?> Function(AppAccountCommands)>{
    'restore': (commands) async => commands.restore(),
    'startQr': (commands) => commands.startQrAuth(appIdOverride: 'explicit'),
    'pollQr': (commands) => commands.pollQrStatus(_device),
    'completeQr': (commands) => commands.completeQrAuth(_device),
    'signIn': (commands) =>
        commands.signInWithTokens(refreshToken: 'fixture-refresh'),
    'disconnect': (commands) async => commands.disconnect(),
  };
  for (final entry in actions.entries) {
    test(
      'accepted ${entry.key} retains its actual future through retirement',
      () async {
        final raw = _Account()..gate = Completer<void>();
        addTearDown(raw.dispose);
        addTearDown(() {
          if (!raw.gate!.isCompleted) raw.gate!.complete();
        });
        final commands = AppAccountCommands(account: raw);
        final accepted = entry.value(commands);
        expect(raw.calls, hasLength(1));
        commands.beginRetirement();
        var drained = false;
        final draining = commands.drainAccepted();
        unawaited(draining.then((_) => drained = true));
        await Future<void>.delayed(Duration.zero);
        expect(drained, isFalse);
        expect(raw.hasCredentials, isTrue);
        expect(raw.calls, hasLength(1));
        raw.gate!.complete();
        await accepted;
        await draining;
        expect(drained, isTrue);
        expect(raw.calls, hasLength(1));
      },
    );
  }

  test('Android AppID directive remains synchronous and retirement awaits owner ACK', () async {
    final rpc = _Rpc();
    final raw = OwnerAccountFacade(rpc: rpc);
    addTearDown(rpc.controller.close);
    addTearDown(raw.close);
    final commands = AppAccountCommands(account: raw, saveAppId: raw.saveAppId);
    commands.setAppId('12345');
    expect(rpc.directives, hasLength(1));
    expect(rpc.directives.single.$1, 'account.setAppId');
    expect(rpc.directives.single.$2, {'value': '12345'});
    final saving = commands.saveAppId('12345');
    await rpc.saveEntered.future;
    commands.beginRetirement();
    var drained = false;
    final draining = commands.drainAccepted();
    unawaited(draining.then((_) => drained = true));
    commands.cancelAuthorizing();
    await expectLater(commands.saveAppId('late'), throwsStateError);
    await Future<void>.delayed(Duration.zero);
    expect(drained, isFalse);
    expect(rpc.calls, 1);
    expect(
      rpc.directives.every((directive) => directive.$1 == 'account.setAppId'),
      isTrue,
    );
    rpc.saveReply.complete(_ownerReply());
    await saving;
    await draining;
    expect(commands.appId, '12345');
    expect(raw.appIdConfirmed, isTrue);
    expect(rpc.calls, 1);
  });

  test(
    'unconfirmed injected AppID save fails drain without replaying mutation',
    () async {
      final raw = _Account();
      addTearDown(raw.dispose);
      final ack = Completer<void>();
      var saves = 0;
      final commands = AppAccountCommands(
        account: raw,
        saveAppId: (_) {
          saves++;
          return ack.future;
        },
      );
      final saving = commands.saveAppId('12345');
      final failedSave = expectLater(saving, throwsA(isA<StateError>()));
      final draining = commands.drainAccepted();
      final failedDrain = expectLater(draining, throwsA(isA<StateError>()));
      ack.completeError(StateError('AppID acknowledgement unavailable'));
      await failedSave;
      await failedDrain;
      await expectLater(commands.drainAccepted(), throwsA(isA<StateError>()));
      expect(saves, 1);
      expect(raw.calls, isEmpty);
    },
  );

  test('older AppID confirmation cannot hide a newer uncertain save', () async {
    final raw = _Account();
    addTearDown(raw.dispose);
    final replies = <Completer<void>>[];
    final commands = AppAccountCommands(
      account: raw,
      saveAppId: (_) {
        final reply = Completer<void>();
        replies.add(reply);
        return reply.future;
      },
    );
    final first = commands.saveAppId('first');
    final second = commands.saveAppId('second');
    final failedSecond = expectLater(second, throwsStateError);
    replies[1].completeError(StateError('Newer save acknowledgement lost'));
    await failedSecond;
    replies[0].complete();
    await first;
    await expectLater(commands.drainAccepted(), throwsStateError);
    expect(replies, hasLength(2));
  });

  test(
    'later AppID confirmation survives an older delayed failure reply',
    () async {
      final raw = _Account();
      addTearDown(raw.dispose);
      final replies = <Completer<void>>[];
      final commands = AppAccountCommands(
        account: raw,
        saveAppId: (_) {
          final reply = Completer<void>();
          replies.add(reply);
          return reply.future;
        },
      );
      final first = commands.saveAppId('first');
      final failedFirst = expectLater(first, throwsStateError);
      final second = commands.saveAppId('second');
      replies[1].complete();
      await second;
      replies[0].completeError(StateError('Older reply delayed'));
      await failedFirst;
      await commands.drainAccepted();
      expect(replies, hasLength(2));
    },
  );
}
