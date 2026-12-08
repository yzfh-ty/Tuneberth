import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/core/auth/cloud115_account.dart';
import 'package:tuneberth/core/auth/cloud115_user.dart';
import 'package:tuneberth/core/network/cloud115_content_identity.dart';
import 'package:tuneberth/core/network/cloud115_gateway.dart';
import 'package:tuneberth/core/network/open115_exception.dart';
import 'package:tuneberth/core/owner/owner_gateway.dart';
import 'package:tuneberth/core/owner/owner_model_codec.dart';
import 'package:tuneberth/core/owner/owner_rpc.dart';
import 'package:tuneberth/features/library/data/cloud_media_content_verifier.dart';
import 'package:tuneberth/features/library/domain/media_content_verification.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';

const _sha1 = '0123456789abcdef0123456789abcdef01234567';
const _target = MusicTrack(
  id: '115:file',
  sourceId: 'file',
  sourceType: MusicSourceType.cloud115,
  title: 'Fixture',
  pickCode: 'untrusted-db-pick',
);

final _cancelled = isA<Open115Exception>().having(
  (error) => error.kind,
  'kind',
  Open115ErrorKind.cancelled,
);

final class _Account extends Fake implements Cloud115Account {
  @override
  bool isConnected = true;
  @override
  bool disconnectPending = false;
  @override
  bool isDisconnecting = false;
  @override
  int? authorizationGeneration = 7;
  @override
  String appId = 'fixture-app';
  @override
  Cloud115User? user = const Cloud115User(userId: 'user', userName: 'Fixture');
}

final class _Gateway extends Fake
    implements Cloud115Gateway, Cloud115FreshContentGateway {
  @override
  int sessionEpoch = 900;
  int generation = 7;
  String appId = 'fixture-app';
  String userId = 'user';
  String fileId = 'file';
  int freshCalls = 0;
  Future<void> Function()? beforeResponse;

  Cloud115ContentIdentity get identity => Cloud115ContentIdentity(
    file: Cloud115FileContent(fileId: fileId, sha1: _sha1, byteSize: 123),
    userId: userId,
    authorizationGeneration: generation,
    sessionEpoch: sessionEpoch,
    appId: appId,
  );

  @override
  Future<Cloud115ContentIdentity> fetchFreshContentIdentity(
    String trackId, {
    bool Function()? isCancelled,
  }) async {
    freshCalls++;
    final observed = identity;
    await beforeResponse?.call();
    // Deliberately ignores cancellation: the owner handler and facade must
    // also fence an otherwise successful late network implementation.
    return observed;
  }

  @override
  bool isContentIdentityCurrent(Cloud115ContentIdentity value) =>
      value.hasSameAuthorityAs(identity);
}

final class _OrdinaryGateway extends Fake implements Cloud115Gateway {
  @override
  int get sessionEpoch => 900;
}

final class _Rpc implements OwnerRpc, OwnerRpcReady {
  _Rpc(this.handler);
  final OwnerRpcHandler handler;
  final _events = StreamController<OwnerRpcEvent>.broadcast(sync: true);
  final calls = <String>[];
  final payloads = <Map<String, Object?>>[];
  final directives = <String>[];
  Future<void> Function()? onEnsure;
  int ensureCalls = 0;
  @override
  String bootId = 'boot';
  @override
  bool isClosed = false;
  @override
  Stream<OwnerRpcEvent> get events => _events.stream;

  void connect(String boot) {
    bootId = boot;
    _events.add(OwnerRpcEvent('connected', {'bootId': boot}));
  }

  void disconnect() {
    bootId = '';
    _events.add(const OwnerRpcEvent('disconnected', {}));
  }

  @override
  Future<void> ensureConnected() async {
    ensureCalls++;
    await onEnsure?.call();
  }

  @override
  void directive(String operation, Map<String, Object?> payload) =>
      directives.add(operation);

  @override
  Future<Map<String, Object?>> call(
    String operation,
    Map<String, Object?> payload, {
    void Function(Map<String, Object?> progress)? onProgress,
    bool Function()? isCancelled,
  }) async {
    calls.add(operation);
    payloads.add(_copy(payload));
    return _copy(
      await handler.handle(
        operation,
        _copy(payload),
        OwnerCallContext(
          connectionId: 'fixture-connection',
          requestId: calls.length,
          isCancelled: isCancelled ?? () => false,
          progress: (value) => onProgress?.call(_copy(value)),
        ),
      ),
    );
  }

  Future<void> close() async {
    isClosed = true;
    await _events.close();
  }
}

Map<String, Object?> _copy(Map<String, Object?> value) =>
    OwnerModelCodec.object(jsonDecode(jsonEncode(value)));

void main() {
  late _Gateway gateway;
  late _Account account;
  late _Rpc rpc;
  late OwnerGatewayFacade facade;
  var uiEpoch = 3;

  setUp(() {
    uiEpoch = 3;
    gateway = _Gateway();
    account = _Account();
    rpc = _Rpc(OwnerGatewayHandler(gateway: gateway));
    facade = OwnerGatewayFacade(
      rpc: rpc,
      sessionEpoch: () => uiEpoch,
      account: account,
    );
  });

  tearDown(() async {
    facade.dispose();
    await rpc.close();
  });

  test(
    'first connection captures account and boot only after attaching',
    () async {
      rpc.bootId = '';
      account.isConnected = false;
      account.authorizationGeneration = null;
      rpc.onEnsure = () async {
        rpc.connect('first-boot');
        uiEpoch = 12;
        account.isConnected = true;
        account.authorizationGeneration = 7;
      };
      final identity = await facade.fetchFreshContentIdentity('115:file');
      expect(identity.ownerBootId, 'first-boot');
      // UI and owner epoch counters intentionally have unrelated histories.
      expect(identity.sessionEpoch, 900);
      expect(uiEpoch, 12);
      expect(facade.isContentIdentityCurrent(identity), isTrue);
      expect(rpc.ensureCalls, 1);
      expect(rpc.calls, ['gateway.freshContent']);
      expect(rpc.payloads, [
        {'trackId': '115:file'},
      ]);
    },
  );

  test('same boot reconnect never revives an old issued observation', () async {
    final old = await facade.fetchFreshContentIdentity('115:file');
    expect(facade.isContentIdentityCurrent(old), isTrue);
    rpc.disconnect();
    rpc.connect('boot');
    // Deliberately keep the fake account and UI epoch unchanged: the private
    // connection stamp must independently revoke the old observation.
    expect(facade.isContentIdentityCurrent(old), isFalse);
    final current = await facade.fetchFreshContentIdentity('115:file');
    expect(facade.isContentIdentityCurrent(current), isTrue);
    expect(facade.isContentIdentityCurrent(old), isFalse);
  });

  test(
    'reattaching a replacement boot issues against its post-connect scope',
    () async {
      final old = await facade.fetchFreshContentIdentity('115:file');
      rpc.disconnect();
      rpc.onEnsure = () async {
        rpc.connect('replacement-boot');
        uiEpoch++;
      };
      final current = await facade.fetchFreshContentIdentity('115:file');
      expect(current.ownerBootId, 'replacement-boot');
      expect(facade.isContentIdentityCurrent(current), isTrue);
      expect(facade.isContentIdentityCurrent(old), isFalse);
      expect(gateway.freshCalls, 2);
    },
  );

  test('copied DTO scopes do not reproduce the private issued stamp', () async {
    final issued = await facade.fetchFreshContentIdentity('115:file');
    final copied = gateway.identity.forOwnerBoot('boot');
    expect(copied.hasSameAuthorityAs(issued), isTrue);
    expect(facade.isContentIdentityCurrent(copied), isFalse);
  });

  test('fresh requests do not re-register restored database tracks', () async {
    facade.registerKnownTrack(_target);
    expect(rpc.directives, ['gateway.register']);
    rpc.directives.clear();
    rpc.connect('new-boot');
    await facade.fetchFreshContentIdentity(_target.id);
    expect(rpc.directives, isEmpty);
    expect(rpc.calls, ['gateway.freshContent']);
    expect(gateway.freshCalls, 1);
  });

  test(
    'cancellation before connection performs neither attach nor fresh work',
    () async {
      await expectLater(
        facade.fetchFreshContentIdentity('115:file', isCancelled: () => true),
        throwsA(_cancelled),
      );
      expect(rpc.ensureCalls, 0);
      expect(rpc.calls, isEmpty);
    },
  );

  test(
    'cancellation while establishing the first lease starts no query',
    () async {
      var cancelled = false;
      rpc.onEnsure = () async {
        rpc.connect('first-boot');
        cancelled = true;
      };
      await expectLater(
        facade.fetchFreshContentIdentity(
          '115:file',
          isCancelled: () => cancelled,
        ),
        throwsA(_cancelled),
      );
      expect(rpc.calls, isEmpty);
    },
  );

  test('an owner response for another file never crosses the facade', () async {
    gateway.fileId = 'another-file';
    await expectLater(
      facade.fetchFreshContentIdentity('115:file'),
      throwsA(isA<OwnerProtocolException>()),
    );
  });

  for (final change in ['app', 'authorization', 'owner epoch', 'user']) {
    test(
      'handler rechecks $change even after a successful late backend result',
      () async {
        final entered = Completer<void>();
        final released = Completer<void>();
        gateway.beforeResponse = () {
          entered.complete();
          return released.future;
        };
        final checking = expectLater(
          facade.fetchFreshContentIdentity('115:file'),
          throwsA(_cancelled),
        );
        await entered.future;
        switch (change) {
          case 'app':
            gateway.appId = 'new-app';
          case 'authorization':
            gateway.generation++;
          case 'owner epoch':
            gateway.sessionEpoch++;
          case 'user':
            gateway.userId = 'another-user';
        }
        released.complete();
        await checking;
      },
    );
  }

  for (final change in ['app', 'authorization']) {
    test(
      'proof fresh recheck observes hidden backend $change replacement without UI events',
      () async {
        final verifier = CloudMediaContentVerifier(gateway: facade);
        addTearDown(verifier.close);
        final issued = await facade.fetchFreshContentIdentity('115:file');
        final proof = await verifier.verifyTarget(
          _target,
          expected: MediaContentFingerprint(sha1: _sha1, byteSize: 123),
        );
        if (change == 'app') {
          gateway.appId = 'hidden-new-app';
        } else {
          gateway.generation++;
        }
        // The front projection still appears current. Only another owner call
        // can discover that its account snapshot is no longer authoritative.
        expect(uiEpoch, 3);
        expect(facade.isContentIdentityCurrent(issued), isTrue);
        await expectLater(
          proof.ensureCurrent(),
          throwsA(
            isA<MediaContentVerificationException>().having(
              (error) => error.failure,
              'failure',
              MediaContentVerificationFailure.sourceChanged,
            ),
          ),
        );
        expect(gateway.freshCalls, 3);
      },
    );
  }

  for (final change in [
    'UI epoch',
    'boot',
    'same boot connection',
    'dispose',
  ]) {
    test('facade rejects a pending result after $change replacement', () async {
      final entered = Completer<void>();
      final released = Completer<void>();
      gateway.beforeResponse = () {
        entered.complete();
        return released.future;
      };
      final checking = expectLater(
        facade.fetchFreshContentIdentity('115:file'),
        throwsA(_cancelled),
      );
      await entered.future;
      switch (change) {
        case 'UI epoch':
          uiEpoch++;
        case 'boot':
          rpc.bootId = 'another-boot';
        case 'same boot connection':
          rpc.disconnect();
          rpc.connect('boot');
        case 'dispose':
          facade.dispose();
      }
      released.complete();
      await checking;
      expect(rpc.isClosed, isFalse);
    });
  }

  test('front authority changes during a request cannot silently issue a new scope', () async {
    final entered = Completer<void>();
    final released = Completer<void>();
    gateway.beforeResponse = () {
      entered.complete();
      return released.future;
    };
    final checking = expectLater(
      facade.fetchFreshContentIdentity('115:file'),
      throwsA(_cancelled),
    );
    await entered.future;
    // Keep the UI epoch fixed, as an AppID acknowledgement can do.
    account.appId = 'new-front-app';
    released.complete();
    await checking;
    expect(uiEpoch, 3);
  });

  test(
    'ordinary backend playback gateways can omit the fresh capability',
    () async {
      final handler = OwnerGatewayHandler(gateway: _OrdinaryGateway());
      await expectLater(
        handler.handle(
          'gateway.freshContent',
          {'trackId': '115:file'},
          OwnerCallContext(
            connectionId: 'connection',
            requestId: 1,
            isCancelled: () => false,
            progress: (_) {},
          ),
        ),
        throwsA(
          isA<Open115Exception>().having(
            (error) => error.kind,
            'kind',
            Open115ErrorKind.apiError,
          ),
        ),
      );
    },
  );
}
