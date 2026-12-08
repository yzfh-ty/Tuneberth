import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/features/library/domain/media_content_verification.dart';

final _fingerprint = MediaContentFingerprint(
  sha1: List.filled(40, 'a').join(),
  byteSize: 123,
);

TypeMatcher<MediaContentVerificationException> _failure(
  MediaContentVerificationFailure value,
) => isA<MediaContentVerificationException>().having(
  (error) => error.failure,
  'failure',
  value,
);

void main() {
  test('complete fingerprints normalize case and preserve exact byte size', () {
    final upper = MediaContentFingerprint(
      sha1: List.filled(40, 'A').join(),
      byteSize: 123,
    );
    expect(upper, _fingerprint);
    expect(upper.hashCode, _fingerprint.hashCode);
    expect(MediaContentFingerprint.fromJson(upper.toJson()), _fingerprint);
    expect(
      MediaContentFingerprint(
        sha1: _fingerprint.sha1,
        byteSize: MediaContentFingerprint.maximumByteSize,
      ).byteSize,
      MediaContentFingerprint.maximumByteSize,
    );
  });

  test(
    'unknown sizes and tolerant display metadata cannot become evidence',
    () {
      for (final value in <Object?>[
        null,
        [],
        {'sha1': _fingerprint.sha1},
        {..._fingerprint.toJson(), 'extra': true},
        {..._fingerprint.toJson(), 'byteSize': '123'},
        {..._fingerprint.toJson(), 'byteSize': 123.0},
        {..._fingerprint.toJson(), 'byteSize': 0},
        {..._fingerprint.toJson(), 'byteSize': -1},
        {
          ..._fingerprint.toJson(),
          'byteSize': MediaContentFingerprint.maximumByteSize + 1,
        },
        {..._fingerprint.toJson(), 'sha1': ''},
        {..._fingerprint.toJson(), 'sha1': '${_fingerprint.sha1}\n'},
        {..._fingerprint.toJson(), 'sha1': List.filled(40, 'g').join()},
      ]) {
        expect(
          () => MediaContentFingerprint.fromJson(value),
          throwsA(_failure(MediaContentVerificationFailure.invalidTarget)),
        );
      }
    },
  );

  test('observations freeze scope and recheck on every request', () async {
    final scope = {'kind': 'fixture', 'generation': '1'};
    var reads = 0;
    final proof = VerifiedMediaContent(
      trackId: 'track:one',
      fingerprint: _fingerprint,
      sourceScope: scope,
      recheck: (_) async => reads++,
    );
    scope['generation'] = '2';
    expect(proof.sourceScope['generation'], '1');
    expect(() => proof.sourceScope.clear(), throwsUnsupportedError);
    await proof.ensureCurrent();
    await proof.ensureCurrent();
    expect(reads, 2);
    await proof.close();
    await expectLater(
      proof.ensureCurrent(),
      throwsA(_failure(MediaContentVerificationFailure.cancelled)),
    );
    expect(reads, 2);
  });

  test('scope and target reject ambiguous or malformed text', () {
    for (final scope in <Map<String, String>>[
      {},
      {'': 'fixture'},
      {'kind': ''},
      {'kind': String.fromCharCode(0xd800)},
      {for (var index = 0; index < 33; index++) 'key$index': 'value'},
    ]) {
      expect(
        () => VerifiedMediaContent(
          trackId: 'track:one',
          fingerprint: _fingerprint,
          sourceScope: scope,
          recheck: (_) async {},
        ),
        throwsA(_failure(MediaContentVerificationFailure.invalidTarget)),
      );
    }
    expect(
      () => VerifiedMediaContent(
        trackId: String.fromCharCode(0xd800),
        fingerprint: _fingerprint,
        sourceScope: {'kind': 'fixture'},
        recheck: (_) async {},
      ),
      throwsA(_failure(MediaContentVerificationFailure.invalidTarget)),
    );
  });

  test(
    'cancellation before or during observation cannot return success',
    () async {
      final entered = Completer<void>();
      final release = Completer<void>();
      bool Function()? observedCancellation;
      final proof = VerifiedMediaContent(
        trackId: 'track:one',
        fingerprint: _fingerprint,
        sourceScope: {'kind': 'fixture'},
        recheck: (cancelled) async {
          observedCancellation = cancelled;
          entered.complete();
          await release.future;
        },
      );
      await expectLater(
        proof.ensureCurrent(isCancelled: () => true),
        throwsA(_failure(MediaContentVerificationFailure.cancelled)),
      );
      expect(entered.isCompleted, isFalse);
      var cancelled = false;
      final operation = proof.ensureCurrent(isCancelled: () => cancelled);
      final check = expectLater(
        operation,
        throwsA(_failure(MediaContentVerificationFailure.cancelled)),
      );
      await entered.future;
      cancelled = true;
      expect(observedCancellation!(), isTrue);
      release.complete();
      await check;
    },
  );

  test('close synchronously revokes an in-flight observation', () async {
    final entered = Completer<void>();
    final release = Completer<void>();
    bool Function()? observedCancellation;
    final proof = VerifiedMediaContent(
      trackId: 'track:one',
      fingerprint: _fingerprint,
      sourceScope: {'kind': 'fixture'},
      recheck: (cancelled) async {
        observedCancellation = cancelled;
        entered.complete();
        await release.future;
      },
    );
    final check = expectLater(
      proof.ensureCurrent(),
      throwsA(_failure(MediaContentVerificationFailure.cancelled)),
    );
    await entered.future;
    final close = proof.close();
    expect(observedCancellation!(), isTrue);
    release.complete();
    await close;
    await check;
  });

  test('unknown provider failures expose no raw source details', () async {
    final proof = VerifiedMediaContent(
      trackId: 'track:one',
      fingerprint: _fingerprint,
      sourceScope: {'kind': 'fixture'},
      recheck: (_) async => throw StateError('private-path/account/URL'),
    );
    await expectLater(
      proof.ensureCurrent(),
      throwsA(
        _failure(MediaContentVerificationFailure.unavailable).having(
          (error) => error.toString(),
          'safe public error',
          isNot(contains('private-path')),
        ),
      ),
    );
  });

  test(
    'throwing cancellation callbacks are sanitized before source work',
    () async {
      var reads = 0;
      final proof = VerifiedMediaContent(
        trackId: 'track:one',
        fingerprint: _fingerprint,
        sourceScope: {'kind': 'fixture'},
        recheck: (_) async => reads++,
      );

      await expectLater(
        proof.ensureCurrent(
          isCancelled: () => throw StateError('private-path/account/URL'),
        ),
        throwsA(
          _failure(MediaContentVerificationFailure.unavailable).having(
            (error) => error.toString(),
            'safe callback error',
            isNot(contains('private-path')),
          ),
        ),
      );
      expect(reads, 0);
    },
  );

  test(
    'a callback failure during provider-error cleanup stays sanitized',
    () async {
      var checks = 0;
      final proof = VerifiedMediaContent(
        trackId: 'track:one',
        fingerprint: _fingerprint,
        sourceScope: {'kind': 'fixture'},
        recheck: (_) async => throw StateError('private-provider-URL'),
      );

      await expectLater(
        proof.ensureCurrent(
          isCancelled: () {
            if (++checks > 1) throw StateError('private-callback-path');
            return false;
          },
        ),
        throwsA(
          _failure(MediaContentVerificationFailure.unavailable).having(
            (error) => error.toString(),
            'safe cleanup error',
            isNot(contains('private-')),
          ),
        ),
      );
      expect(checks, 2);
    },
  );

  for (final callbackThrows in [false, true]) {
    test(
      'callback close revokes before recheck even when throwing=$callbackThrows',
      () async {
        var reads = 0;
        final proof = VerifiedMediaContent(
          trackId: 'track:one',
          fingerprint: _fingerprint,
          sourceScope: {'kind': 'fixture'},
          recheck: (_) async => reads++,
        );

        await expectLater(
          proof.ensureCurrent(
            isCancelled: () {
              unawaited(proof.close());
              if (callbackThrows) throw StateError('private-callback-path');
              return false;
            },
          ),
          throwsA(_failure(MediaContentVerificationFailure.cancelled)),
        );
        expect(reads, 0);
      },
    );
  }
}
