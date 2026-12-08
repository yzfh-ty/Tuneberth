import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/app/app_gateway_commands.dart';
import 'package:tuneberth/core/network/cloud115_content_identity.dart';
import 'package:tuneberth/core/network/cloud115_gateway.dart';
import 'package:tuneberth/core/network/open115_exception.dart';
import 'package:tuneberth/features/library/data/cloud_media_content_verifier.dart';
import 'package:tuneberth/features/library/domain/media_content_verification.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';

const _sha1 = '0123456789abcdef0123456789abcdef01234567';
const _otherSha1 = '1123456789abcdef0123456789abcdef01234567';
const _target = MusicTrack(
  id: '115:file',
  sourceId: 'file',
  sourceType: MusicSourceType.cloud115,
  title: 'Selected target',
  // Untrusted display/cache metadata must not decide verification.
  sha1: _otherSha1,
  fileSize: 999,
  pickCode: 'untrusted-pick-code',
);
final _expected = MediaContentFingerprint(sha1: _sha1, byteSize: 123);

Cloud115ContentIdentity _identity({
  String fileId = 'file',
  String sha1 = _sha1,
  int bytes = 123,
  String userId = 'user',
  int generation = 7,
  int epoch = 8,
  String appId = 'app',
  String? bootId,
}) => Cloud115ContentIdentity(
  file: Cloud115FileContent(fileId: fileId, sha1: sha1, byteSize: bytes),
  userId: userId,
  authorizationGeneration: generation,
  sessionEpoch: epoch,
  appId: appId,
  ownerBootId: bootId,
);

TypeMatcher<MediaContentVerificationException> _failure(
  MediaContentVerificationFailure failure,
) => isA<MediaContentVerificationException>().having(
  (error) => error.failure,
  'failure',
  failure,
);

final class _OrdinaryGateway extends Fake implements Cloud115Gateway {}

final class _FreshGateway extends Fake
    implements Cloud115Gateway, Cloud115FreshContentGateway {
  Cloud115ContentIdentity identity = _identity();
  bool current = true;
  final requested = <String>[];
  var currentChecks = 0;
  void Function(int check)? onCurrentCheck;
  Future<void> Function()? beforeResponse;
  Object? failure;
  bool Function()? lastCancellation;

  @override
  int get sessionEpoch => 8;

  @override
  bool isContentIdentityCurrent(Cloud115ContentIdentity identity) {
    currentChecks++;
    onCurrentCheck?.call(currentChecks);
    return current;
  }

  @override
  Future<Cloud115ContentIdentity> fetchFreshContentIdentity(
    String trackId, {
    bool Function()? isCancelled,
  }) async {
    requested.add(trackId);
    lastCancellation = isCancelled;
    await beforeResponse?.call();
    if (failure case final error?) throw error;
    return identity;
  }
}

void main() {
  late _FreshGateway gateway;
  late CloudMediaContentVerifier verifier;

  setUp(() {
    gateway = _FreshGateway();
    verifier = CloudMediaContentVerifier(gateway: gateway);
  });

  tearDown(() => verifier.close());

  test(
    'fresh facts replace stale track tags and each recheck requests again',
    () async {
      final proof = await verifier.verifyTarget(_target, expected: _expected);
      expect(proof.trackId, _target.id);
      expect(proof.fingerprint, _expected);
      expect(proof.sourceScope['authorizationGeneration'], '7');
      expect(proof.sourceScope.values, isNot(contains('untrusted-pick-code')));
      await proof.ensureCurrent();
      await proof.ensureCurrent();
      expect(gateway.requested, ['115:file', '115:file', '115:file']);
    },
  );

  test(
    'initial full content mismatch has its dedicated safe failure',
    () async {
      gateway.identity = _identity(sha1: _otherSha1);
      await expectLater(
        verifier.verifyTarget(_target, expected: _expected),
        throwsA(_failure(MediaContentVerificationFailure.contentMismatch)),
      );
      gateway.identity = _identity(bytes: 124);
      await expectLater(
        verifier.verifyTarget(_target, expected: _expected),
        throwsA(_failure(MediaContentVerificationFailure.contentMismatch)),
      );
    },
  );

  final invalidTargets = <String, MusicTrack>{
    'local': _target.copyWith(sourceType: MusicSourceType.local),
    'temporary': _target.copyWith(isTemporary: true),
    'wrong prefix': _target.copyWith(id: 'cloud:file'),
    'empty id': _target.copyWith(id: '115:'),
    'different source id': _target.copyWith(sourceId: 'other-file'),
    'restored cloud record': _target.copyWith(
      restoredFrom: const RestoredTrackOrigin(
        libraryId: '0123456789abcdef0123456789abcdef',
        trackId: '115:old-file',
        sourceType: MusicSourceType.cloud115,
      ),
    ),
    'unresolved': _target.copyWith(sourceType: MusicSourceType.unresolved),
  };
  for (final entry in invalidTargets.entries) {
    test('adapter itself rejects ${entry.key} without gateway work', () async {
      await expectLater(
        verifier.verifyTarget(entry.value, expected: _expected),
        throwsA(_failure(MediaContentVerificationFailure.invalidTarget)),
      );
      expect(gateway.requested, isEmpty);
    });
  }

  test(
    'ordinary playback gateways do not acquire a mandatory capability',
    () async {
      final ordinary = CloudMediaContentVerifier(gateway: _OrdinaryGateway());
      addTearDown(ordinary.close);
      await expectLater(
        ordinary.verifyTarget(_target, expected: _expected),
        throwsA(_failure(MediaContentVerificationFailure.unavailable)),
      );
    },
  );

  for (final entry in <String, Cloud115ContentIdentity>{
    'content hash': _identity(sha1: _otherSha1),
    'content size': _identity(bytes: 124),
    'user': _identity(userId: 'another-user'),
    'authorization': _identity(generation: 9),
    'owner epoch': _identity(epoch: 10),
    'app': _identity(appId: 'another-app'),
    'owner boot': _identity(bootId: 'new-boot'),
  }.entries) {
    test(
      'fresh recheck rejects changed ${entry.key} even if cached stamp says current',
      () async {
        final proof = await verifier.verifyTarget(_target, expected: _expected);
        gateway.identity = entry.value;
        await expectLater(
          proof.ensureCurrent(),
          throwsA(_failure(MediaContentVerificationFailure.sourceChanged)),
        );
        expect(gateway.requested, hasLength(2));
      },
    );
  }

  test(
    'a fresh response for another file is never a valid observation',
    () async {
      gateway.identity = _identity(fileId: 'another-file');
      await expectLater(
        verifier.verifyTarget(_target, expected: _expected),
        throwsA(_failure(MediaContentVerificationFailure.sourceChanged)),
      );
    },
  );

  test(
    'locally revoked authority rejects a proof without querying a new account',
    () async {
      final proof = await verifier.verifyTarget(_target, expected: _expected);
      gateway.current = false;
      await expectLater(
        proof.ensureCurrent(),
        throwsA(_failure(MediaContentVerificationFailure.sourceChanged)),
      );
      expect(gateway.requested, hasLength(1));
    },
  );

  test(
    'backend revocation during a fresh request becomes sourceChanged',
    () async {
      gateway.failure = const Open115Exception(
        kind: Open115ErrorKind.cancelled,
        message: 'unsafe backend detail',
      );
      await expectLater(
        verifier.verifyTarget(_target, expected: _expected),
        throwsA(_failure(MediaContentVerificationFailure.sourceChanged)),
      );
    },
  );

  for (final failure in <Object>[
    StateError('/private/path?token=secret'),
    const FormatException('Bearer secret'),
    const Open115Exception(
      kind: Open115ErrorKind.network,
      message: 'https://private.invalid/?token=secret',
    ),
  ]) {
    test(
      'raw ${failure.runtimeType} failures never escape the adapter',
      () async {
        gateway.failure = failure;
        await expectLater(
          verifier.verifyTarget(_target, expected: _expected),
          throwsA(
            _failure(MediaContentVerificationFailure.unavailable).having(
              (error) => error.toString(),
              'safe text',
              allOf(isNot(contains('secret')), isNot(contains('/private/'))),
            ),
          ),
        );
      },
    );
  }

  test('cancellation before entry takes priority over invalid input', () async {
    await expectLater(
      verifier.verifyTarget(
        invalidTargets['local']!,
        expected: _expected,
        isCancelled: () => true,
      ),
      throwsA(_failure(MediaContentVerificationFailure.cancelled)),
    );
    expect(gateway.requested, isEmpty);
  });

  test('cancellation takes priority over a late provider failure', () async {
    final entered = Completer<void>();
    final released = Completer<void>();
    var cancelled = false;
    gateway.beforeResponse = () {
      entered.complete();
      return released.future;
    };
    gateway.failure = StateError('private token');
    final checking = expectLater(
      verifier.verifyTarget(
        _target,
        expected: _expected,
        isCancelled: () => cancelled,
      ),
      throwsA(_failure(MediaContentVerificationFailure.cancelled)),
    );
    await entered.future;
    cancelled = true;
    expect(gateway.lastCancellation!(), isTrue);
    released.complete();
    await checking;
  });

  test('throwing cancellation callbacks remain safe failures', () async {
    await expectLater(
      verifier.verifyTarget(
        _target,
        expected: _expected,
        isCancelled: () => throw StateError('private token'),
      ),
      throwsA(_failure(MediaContentVerificationFailure.unavailable)),
    );
    expect(gateway.requested, isEmpty);
  });

  test(
    'closing drains pending fresh reads and immediately revokes their result',
    () async {
      final entered = Completer<void>();
      final released = Completer<void>();
      gateway.beforeResponse = () {
        entered.complete();
        return released.future;
      };
      final checking = expectLater(
        verifier.verifyTarget(_target, expected: _expected),
        throwsA(_failure(MediaContentVerificationFailure.cancelled)),
      );
      await entered.future;
      var drained = false;
      final closing = verifier.close().then((_) => drained = true);
      await Future<void>.delayed(Duration.zero);
      expect(drained, isFalse);
      expect(gateway.lastCancellation!(), isTrue);
      released.complete();
      await checking;
      await closing;
      expect(drained, isTrue);
    },
  );

  test('closing also drains an accepted proof recheck', () async {
    final proof = await verifier.verifyTarget(_target, expected: _expected);
    final entered = Completer<void>();
    final released = Completer<void>();
    gateway.beforeResponse = () {
      entered.complete();
      return released.future;
    };
    final checking = expectLater(
      proof.ensureCurrent(),
      throwsA(_failure(MediaContentVerificationFailure.cancelled)),
    );
    await entered.future;
    var drained = false;
    final closing = verifier.close().then((_) => drained = true);
    await Future<void>.delayed(Duration.zero);
    expect(drained, isFalse);
    released.complete();
    await checking;
    await closing;
  });

  test('a synchronous final current check cannot close the verifier and report success', () async {
    final proof = await verifier.verifyTarget(_target, expected: _expected);
    final baseline = gateway.currentChecks;
    gateway.onCurrentCheck = (check) {
      // Recheck makes one preflight, one fresh-response check, then a final
      // original-identity check. Closing at the last callback must still win.
      if (check == baseline + 3) unawaited(verifier.close());
    };
    await expectLater(
      proof.ensureCurrent(),
      throwsA(_failure(MediaContentVerificationFailure.cancelled)),
    );
    expect(gateway.currentChecks, baseline + 3);
  });

  test('proof close cancels pending rechecks and future rechecks', () async {
    final proof = await verifier.verifyTarget(_target, expected: _expected);
    await proof.close();
    await expectLater(
      proof.ensureCurrent(),
      throwsA(_failure(MediaContentVerificationFailure.cancelled)),
    );
    expect(gateway.requested, hasLength(1));
  });

  test('command facade subjects synchronous current checks to retirement admission', () async {
    final commands = AppGatewayCommands(gateway: gateway);
    expect(commands.isContentIdentityCurrent(gateway.identity), isTrue);
    final before = gateway.currentChecks;
    commands.beginRetirement();
    expect(
      () => commands.isContentIdentityCurrent(gateway.identity),
      throwsStateError,
    );
    await expectLater(
      commands.fetchFreshContentIdentity(_target.id),
      throwsStateError,
    );
    expect(gateway.currentChecks, before);
    expect(gateway.requested, isEmpty);
    await commands.drainAccepted();
  });

  test(
    'command facade drains an accepted fresh request while revoking its result',
    () async {
      final commands = AppGatewayCommands(gateway: gateway);
      final entered = Completer<void>();
      final released = Completer<void>();
      gateway.beforeResponse = () {
        entered.complete();
        return released.future;
      };
      final checking = expectLater(
        commands.fetchFreshContentIdentity(_target.id),
        throwsA(
          isA<Open115Exception>().having(
            (error) => error.kind,
            'kind',
            Open115ErrorKind.cancelled,
          ),
        ),
      );
      await entered.future;
      var drained = false;
      final closing = commands.drainAccepted().then((_) => drained = true);
      await Future<void>.delayed(Duration.zero);
      expect(drained, isFalse);
      expect(gateway.lastCancellation!(), isTrue);
      released.complete();
      await checking;
      await closing;
    },
  );
}
