import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/features/library/data/media_relink_content_verifier.dart';
import 'package:tuneberth/features/library/domain/media_content_verification.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';

final _fingerprint = MediaContentFingerprint(
  sha1: List.filled(40, 'a').join(),
  byteSize: 123,
);
const _local = MusicTrack(
  id: 'local:fixture',
  sourceId: '/fixture.flac',
  sourceType: MusicSourceType.local,
  filePath: '/fixture.flac',
  title: 'Fixture',
);
final _saf = _local.copyWith(
  id: 'local:saf:fixture',
  filePath: 'content://fixture/document/audio',
);
final _cloud = _local.copyWith(
  id: '115:fixture',
  sourceType: MusicSourceType.cloud115,
);

TypeMatcher<MediaContentVerificationException> _failure(
  MediaContentVerificationFailure value,
) => isA<MediaContentVerificationException>().having(
  (error) => error.failure,
  'failure',
  value,
);

final class _Verifier implements MediaContentVerifier {
  final targets = <MusicTrack>[];
  Completer<void>? gate;
  Completer<void>? closeGate;
  Completer<void>? recheckGate;
  final recheckEntered = Completer<void>();
  bool Function()? cancellation;
  bool Function()? recheckCancellation;
  void Function()? onEnter;
  void Function()? onRecheck;
  String? returnedTrackId;
  MediaContentFingerprint? returnedFingerprint;
  Object? failure;
  Object? closeFailure;
  var rechecks = 0;
  var closes = 0;

  @override
  Future<VerifiedMediaContent> verifyTarget(
    MusicTrack selectedTarget, {
    required MediaContentFingerprint expected,
    bool Function()? isCancelled,
  }) async {
    targets.add(selectedTarget);
    cancellation = isCancelled;
    onEnter?.call();
    if (gate != null) await gate!.future;
    if (failure case final error?) throw error;
    return VerifiedMediaContent(
      trackId: returnedTrackId ?? selectedTarget.id,
      fingerprint: returnedFingerprint ?? expected,
      sourceScope: {'kind': 'fixture', 'id': selectedTarget.id},
      recheck: (cancelled) async {
        rechecks++;
        recheckCancellation = cancelled;
        if (!recheckEntered.isCompleted) recheckEntered.complete();
        onRecheck?.call();
        if (recheckGate != null) await recheckGate!.future;
      },
    );
  }

  @override
  Future<void> close() async {
    closes++;
    if (closeGate != null) await closeGate!.future;
    if (closeFailure case final error?) throw error;
  }
}

void main() {
  test('routes only explicit current local, SAF and cloud targets', () async {
    final local = _Verifier();
    final saf = _Verifier();
    final cloud = _Verifier();
    final verifier = MediaRelinkContentVerifier(
      local: local,
      saf: saf,
      cloud: cloud,
    );
    addTearDown(verifier.close);
    for (final track in [_local, _saf, _cloud]) {
      final proof = await verifier.verifyTarget(track, expected: _fingerprint);
      expect(proof.trackId, track.id);
      expect(proof.fingerprint, _fingerprint);
      await proof.ensureCurrent();
      await proof.close();
    }
    expect(local.targets, [_local]);
    expect(saf.targets, [_saf]);
    expect(cloud.targets, [_cloud]);
    expect([local.rechecks, saf.rechecks, cloud.rechecks], [1, 1, 1]);
  });

  test('uncertain adapter close is sanitized and retries without reopening admission', () async {
    final local = _Verifier()
      ..closeFailure = StateError('private-provider-uri-fixture');
    final verifier = MediaRelinkContentVerifier(local: local);
    addTearDown(() async {
      local.closeFailure = null;
      await verifier.close();
    });
    await expectLater(
      verifier.close(),
      throwsA(
        _failure(MediaContentVerificationFailure.unavailable).having(
          (error) => error.toString(),
          'safe close failure',
          isNot(contains('private-provider')),
        ),
      ),
    );
    await expectLater(
      verifier.verifyTarget(_local, expected: _fingerprint),
      throwsA(_failure(MediaContentVerificationFailure.cancelled)),
    );
    local.closeFailure = null;
    await verifier.close();
    expect(local.closes, 2);
    expect(local.targets, isEmpty);
  });

  test(
    'unsupported sources cannot fall back to a different verifier',
    () async {
      final local = _Verifier();
      final verifier = MediaRelinkContentVerifier(local: local);
      addTearDown(verifier.close);
      for (final track in [_saf, _cloud]) {
        await expectLater(
          verifier.verifyTarget(track, expected: _fingerprint),
          throwsA(_failure(MediaContentVerificationFailure.unavailable)),
        );
      }
      expect(local.targets, isEmpty);
    },
  );

  test(
    'quarantined, temporary and offline targets perform no media work',
    () async {
      final local = _Verifier();
      final verifier = MediaRelinkContentVerifier(local: local);
      addTearDown(verifier.close);
      for (final track in [
        _local.copyWith(isTemporary: true),
        _local.copyWith(sourceType: MusicSourceType.offline),
        _local.copyWith(sourceType: MusicSourceType.unresolved),
        _local.copyWith(
          restoredFrom: const RestoredTrackOrigin(
            libraryId: '11111111111111111111111111111111',
            trackId: 'old:one',
            sourceType: MusicSourceType.local,
          ),
        ),
      ]) {
        await expectLater(
          verifier.verifyTarget(track, expected: _fingerprint),
          throwsA(_failure(MediaContentVerificationFailure.invalidTarget)),
        );
      }
      expect(local.targets, isEmpty);
    },
  );

  test(
    'adapter response cannot change the selected identity or expected content',
    () async {
      for (final invalidIdentity in [true, false]) {
        final local = _Verifier();
        if (invalidIdentity) {
          local.returnedTrackId = 'local:another';
        } else {
          local.returnedFingerprint = MediaContentFingerprint(
            sha1: _fingerprint.sha1,
            byteSize: 456,
          );
        }
        final verifier = MediaRelinkContentVerifier(local: local);
        await expectLater(
          verifier.verifyTarget(_local, expected: _fingerprint),
          throwsA(_failure(MediaContentVerificationFailure.sourceChanged)),
        );
        await verifier.close();
      }
    },
  );

  test(
    'retirement rejects a reentrant or late result and drains accepted work',
    () async {
      final local = _Verifier()..gate = Completer<void>();
      final verifier = MediaRelinkContentVerifier(local: local);
      local.onEnter = verifier.beginRetirement;
      final check = expectLater(
        verifier.verifyTarget(_local, expected: _fingerprint),
        throwsA(_failure(MediaContentVerificationFailure.cancelled)),
      );
      expect(local.cancellation!(), isTrue);
      var closed = false;
      final closing = verifier.close().then((_) => closed = true);
      await Future<void>.delayed(Duration.zero);
      expect(closed, isFalse);
      local.gate!.complete();
      await check;
      await closing;
      expect(local.closes, 1);
      await expectLater(
        verifier.verifyTarget(_local, expected: _fingerprint),
        throwsA(_failure(MediaContentVerificationFailure.cancelled)),
      );
      expect(local.targets, [_local]);
    },
  );

  test('admission change revokes previously returned proof without another source call', () async {
    var active = true;
    final local = _Verifier();
    final verifier = MediaRelinkContentVerifier(
      local: local,
      requireAdmission: () {
        if (!active) throw StateError('graph retired');
      },
    );
    addTearDown(verifier.close);
    final proof = await verifier.verifyTarget(_local, expected: _fingerprint);
    active = false;
    await expectLater(
      proof.ensureCurrent(),
      throwsA(_failure(MediaContentVerificationFailure.cancelled)),
    );
    await expectLater(
      verifier.verifyTarget(_local, expected: _fingerprint),
      throwsA(_failure(MediaContentVerificationFailure.cancelled)),
    );
    expect(local.rechecks, 0);
    expect(local.targets, [_local]);
  });

  test('close waits for each unique adapter and is idempotent', () async {
    final shared = _Verifier()..closeGate = Completer<void>();
    final verifier = MediaRelinkContentVerifier(
      local: shared,
      saf: shared,
      cloud: shared,
    );
    var closed = false;
    final closing = verifier.close().then((_) => closed = true);
    expect(shared.closes, 1);
    await Future<void>.delayed(Duration.zero);
    expect(closed, isFalse);
    shared.closeGate!.complete();
    await closing;
    await verifier.close();
    expect(shared.closes, 1);
  });

  test(
    'raw source errors are sanitized and cancellation takes precedence',
    () async {
      final local = _Verifier()..failure = StateError('private-source-URL');
      final verifier = MediaRelinkContentVerifier(local: local);
      addTearDown(verifier.close);
      await expectLater(
        verifier.verifyTarget(_local, expected: _fingerprint),
        throwsA(_failure(MediaContentVerificationFailure.unavailable)),
      );
      await expectLater(
        verifier.verifyTarget(
          _local,
          expected: _fingerprint,
          isCancelled: () => true,
        ),
        throwsA(_failure(MediaContentVerificationFailure.cancelled)),
      );
      expect(local.targets, [_local]);
    },
  );

  test(
    'cancellation callback retirement cannot admit an adapter after close',
    () async {
      final local = _Verifier();
      final verifier = MediaRelinkContentVerifier(local: local);
      addTearDown(verifier.close);

      await expectLater(
        verifier.verifyTarget(
          _local,
          expected: _fingerprint,
          isCancelled: () {
            unawaited(verifier.close());
            return false;
          },
        ),
        throwsA(_failure(MediaContentVerificationFailure.cancelled)),
      );

      expect(local.targets, isEmpty);
      await verifier.close();
      expect(local.closes, 1);
    },
  );

  test(
    'admission callback retirement cannot admit an adapter after close',
    () async {
      final local = _Verifier();
      late MediaRelinkContentVerifier verifier;
      verifier = MediaRelinkContentVerifier(
        local: local,
        requireAdmission: () => unawaited(verifier.close()),
      );
      addTearDown(verifier.close);

      await expectLater(
        verifier.verifyTarget(_local, expected: _fingerprint),
        throwsA(_failure(MediaContentVerificationFailure.cancelled)),
      );

      expect(local.targets, isEmpty);
      await verifier.close();
      expect(local.closes, 1);
    },
  );

  for (final reentrantRetirement in [false, true]) {
    test(
      'close drains accepted proof recheck with nondraining adapter and reentry=$reentrantRetirement',
      () async {
        final local = _Verifier()..recheckGate = Completer<void>();
        final verifier = MediaRelinkContentVerifier(local: local);
        addTearDown(() async {
          if (!local.recheckGate!.isCompleted) local.recheckGate!.complete();
          await verifier.close();
        });
        final proof = await verifier.verifyTarget(
          _local,
          expected: _fingerprint,
        );
        if (reentrantRetirement) local.onRecheck = verifier.beginRetirement;
        final rejected = expectLater(
          proof.ensureCurrent(),
          throwsA(_failure(MediaContentVerificationFailure.cancelled)),
        );
        await local.recheckEntered.future.timeout(const Duration(seconds: 5));
        var closed = false;
        final closing = verifier.close().then((_) => closed = true);
        await Future<void>.delayed(Duration.zero);

        expect(local.closes, 1);
        expect(local.recheckCancellation!(), isTrue);
        expect(closed, isFalse);
        local.recheckGate!.complete();
        await rejected;
        await closing;
        expect(closed, isTrue);
        expect(local.rechecks, 1);
        await proof.close();
      },
    );
  }
}
