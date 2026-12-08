import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/features/library/data/android_saf_library.dart';
import 'package:tuneberth/features/library/data/android_saf_media_content_verifier.dart';
import 'package:tuneberth/features/library/domain/media_content_verification.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';

const _tree = 'content://test.documents/tree/opaque-root';
const _document =
    'content://test.documents/tree/opaque-root/document/opaque-audio';
const _sha1 = '0123456789abcdef0123456789abcdef01234567';
const _channel = MethodChannel(AndroidSafLibrary.channelName);
final _expected = MediaContentFingerprint(
  sha1: _sha1,
  byteSize: 80 * 1024 * 1024 + 17,
);

MusicTrack _target() => MusicTrack(
  id: AndroidSafLibrary.stableIdForDocument(
    Uri.parse(_document),
    'opaque-audio',
  ),
  sourceId: _tree,
  sourceType: MusicSourceType.local,
  title: 'Selected persistent document',
  filePath: _document,
  // These stale scan/display values must never stand in for a fresh read.
  sha1: 'f' * 40,
  fileSize: 1,
  fileModifiedMicros: 123,
);

Map<String, String> _scope() => {
  'documentUri': _document,
  'authority': 'test.documents',
  'documentId': 'opaque-audio',
  'grantUri': _tree,
  'grantPersistedTime': '1700000000123',
  'byteSize': '${_expected.byteSize}',
  'modifiedMillis': '1700000010123',
  'flags': '0',
  'mime': 'audio/flac',
  'displayName': 'track.flac',
};

Map<String, Object?> _observation({
  Map<String, String>? scope,
  String sha1 = _sha1,
  int? size,
}) => {
  'sha1': sha1,
  'byteSize': size ?? _expected.byteSize,
  'sourceScope': scope ?? _scope(),
};

Matcher _failure(MediaContentVerificationFailure reason) =>
    isA<MediaContentVerificationException>().having(
      (error) => error.failure,
      'failure',
      reason,
    );

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  late AndroidSafLibrary library;
  late AndroidSafMediaContentVerifier verifier;
  late List<MethodCall> calls;
  late Future<Object?> Function(MethodCall) respond;

  setUp(() {
    calls = [];
    respond = (call) async => switch (call.method) {
      'verifyDocumentContent' => _observation(),
      'cancelDocumentVerification' => true,
      'persistedTrees' => <Object?>[],
      _ => null,
    };
    binding.defaultBinaryMessenger.setMockMethodCallHandler(_channel, (call) {
      calls.add(call);
      return respond(call);
    });
    library = AndroidSafLibrary(
      cancellationPollInterval: const Duration(milliseconds: 2),
    );
    verifier = AndroidSafMediaContentVerifier(library: library);
  });

  tearDown(() async {
    await verifier.close();
    await library.dispose();
    binding.defaultBinaryMessenger.setMockMethodCallHandler(_channel, null);
  });

  test('fresh verify and every recheck use a new complete audio operation beyond the backup size ceiling', () async {
    final proof = await verifier.verifyTarget(_target(), expected: _expected);
    expect(proof.trackId, _target().id);
    expect(proof.fingerprint, _expected);
    expect(proof.sourceScope, {'kind': 'android-saf', ..._scope()});
    expect(
      () => proof.sourceScope['grantUri'] = 'forged',
      throwsUnsupportedError,
    );
    await proof.ensureCurrent();
    await proof.ensureCurrent();
    final reads = calls
        .where((call) => call.method == 'verifyDocumentContent')
        .toList();
    expect(reads, hasLength(3));
    final ids = <Object?>{};
    for (final read in reads) {
      final arguments = Map<Object?, Object?>.from(read.arguments as Map);
      expect(arguments.keys.toSet(), {
        'documentUri',
        'verificationId',
        'expectedSha1',
        'expectedByteSize',
      });
      expect(arguments['documentUri'], _document);
      expect(arguments['expectedSha1'], _sha1);
      expect(arguments['expectedByteSize'], _expected.byteSize);
      ids.add(arguments['verificationId']);
    }
    expect(ids, hasLength(3));
    expect(
      calls.every((call) => call.method == 'verifyDocumentContent'),
      isTrue,
    );
  });

  test(
    'temporary grants and unsupported source kinds reject before native reads',
    () async {
      for (final track in [
        _target().copyWith(isTemporary: true),
        _target().copyWith(sourceType: MusicSourceType.unresolved),
        _target().copyWith(sourceType: MusicSourceType.cloud115),
        _target().copyWith(sourceType: MusicSourceType.offline),
        _target().copyWith(filePath: '/untrusted/file.flac'),
        _target().copyWith(filePath: 'file:///untrusted/file.flac'),
        _target().copyWith(
          filePath: 'content://test.documents/document/id?version=old',
        ),
        _target().copyWith(id: ''),
      ]) {
        await expectLater(
          verifier.verifyTarget(track, expected: _expected),
          throwsA(_failure(MediaContentVerificationFailure.invalidTarget)),
        );
      }
      expect(calls, isEmpty);
    },
  );

  for (final code in [
    'PERSISTED_GRANT_REQUIRED',
    'UNSUPPORTED_DOCUMENT',
    'ANCESTRY_UNPROVEN',
  ]) {
    test(
      'native $code is an explicit unsupported persistent target failure',
      () async {
        respond = (_) async =>
            throw PlatformException(code: code, message: _document);
        await expectLater(
          verifier.verifyTarget(_target(), expected: _expected),
          throwsA(_failure(MediaContentVerificationFailure.invalidTarget)),
        );
      },
    );
  }

  test('initial native content mismatch never issues a proof', () async {
    respond = (_) async => throw PlatformException(code: 'CONTENT_MISMATCH');
    await expectLater(
      verifier.verifyTarget(_target(), expected: _expected),
      throwsA(_failure(MediaContentVerificationFailure.contentMismatch)),
    );
  });

  test(
    'a native fingerprint differing from expected is not trusted as success',
    () async {
      respond = (_) async => _observation(sha1: 'f' * 40);
      await expectLater(
        verifier.verifyTarget(_target(), expected: _expected),
        throwsA(_failure(MediaContentVerificationFailure.contentMismatch)),
      );
    },
  );

  test('recheck detects changed content and scope including revoke and regrant time', () async {
    for (final changed in [
      () async => throw PlatformException(code: 'CONTENT_MISMATCH'),
      () async => throw PlatformException(code: 'PERSISTED_GRANT_REQUIRED'),
      () async => _observation(
        scope: {..._scope(), 'grantPersistedTime': '1700000000999'},
      ),
      () async =>
          _observation(scope: {..._scope(), 'modifiedMillis': '1700000010999'}),
      () async =>
          _observation(scope: {..._scope(), 'displayName': 'renamed.flac'}),
    ]) {
      respond = (_) async => _observation();
      final proof = await verifier.verifyTarget(_target(), expected: _expected);
      respond = (_) => changed();
      await expectLater(
        proof.ensureCurrent(),
        throwsA(_failure(MediaContentVerificationFailure.sourceChanged)),
      );
      await proof.close();
    }
  });

  test('malformed or incomplete native scope cannot become a proof', () async {
    for (final value in [
      {..._observation(), 'byteSize': _expected.byteSize.toDouble()},
      {..._observation(), 'sha1': 'not-a-digest'},
      {
        ..._observation(),
        'sourceScope': {..._scope()}..remove('documentId'),
      },
      _observation(
        scope: {
          ..._scope(),
          'documentUri': 'content://test.documents/document/other',
        },
      ),
      _observation(scope: {..._scope(), 'authority': 'different.documents'}),
      _observation(scope: {..._scope(), 'grantUri': 'file:///not-a-grant'}),
      _observation(scope: {..._scope(), 'grantPersistedTime': '-1'}),
      _observation(scope: {..._scope(), 'byteSize': '0'}),
    ]) {
      respond = (_) async => value;
      await expectLater(
        verifier.verifyTarget(_target(), expected: _expected),
        throwsA(_failure(MediaContentVerificationFailure.unavailable)),
      );
    }
  });

  test('already cancelled calls and closed observations cannot issue a native read', () async {
    await expectLater(
      verifier.verifyTarget(
        _target(),
        expected: _expected,
        isCancelled: () => true,
      ),
      throwsA(_failure(MediaContentVerificationFailure.cancelled)),
    );
    expect(calls, isEmpty);
    final proof = await verifier.verifyTarget(_target(), expected: _expected);
    final count = calls.length;
    final closing = proof.close();
    await expectLater(
      proof.ensureCurrent(),
      throwsA(_failure(MediaContentVerificationFailure.cancelled)),
    );
    expect(calls, hasLength(count));
    await closing;
  });

  test('throwing cancellation callbacks are sanitized without exposing their source details', () async {
    await expectLater(
      verifier.verifyTarget(
        _target(),
        expected: _expected,
        isCancelled: () => throw StateError(_document),
      ),
      throwsA(
        isA<MediaContentVerificationException>()
            .having(
              (error) => error.failure,
              'failure',
              MediaContentVerificationFailure.unavailable,
            )
            .having(
              (error) => error.toString(),
              'safe message',
              isNot(contains(_document)),
            ),
      ),
    );
    expect(calls, isEmpty);
  });

  for (final callbackPhase in [1, 2, 3]) {
    test(
      'cancellation callback closing the verifier at pre-read phase $callbackPhase cannot admit native I/O',
      () async {
        var callbacks = 0;
        Future<void>? closing;
        await expectLater(
          verifier.verifyTarget(
            _target(),
            expected: _expected,
            isCancelled: () {
              if (++callbacks == callbackPhase) closing = verifier.close();
              return false;
            },
          ),
          throwsA(_failure(MediaContentVerificationFailure.cancelled)),
        );
        await closing;
        expect(calls, isEmpty);
      },
    );
  }

  test('closing and then throwing from a cancellation callback keeps cancellation priority', () async {
    Future<void>? closing;
    await expectLater(
      verifier.verifyTarget(
        _target(),
        expected: _expected,
        isCancelled: () {
          closing = verifier.close();
          throw StateError(_document);
        },
      ),
      throwsA(_failure(MediaContentVerificationFailure.cancelled)),
    );
    await closing;
    expect(calls, isEmpty);
  });

  test('in-flight cancellation waits for native reader completion and cancellation ACK', () async {
    final read = Completer<Object?>();
    final entered = Completer<void>();
    final cancelEntered = Completer<void>();
    final cancelAck = Completer<Object?>();
    var cancelled = false;
    respond = (call) {
      if (call.method == 'verifyDocumentContent') {
        entered.complete();
        return read.future;
      }
      if (call.method == 'cancelDocumentVerification') {
        cancelEntered.complete();
        return cancelAck.future;
      }
      return Future.value(null);
    };
    var completed = false;
    final verification = verifier
        .verifyTarget(
          _target(),
          expected: _expected,
          isCancelled: () => cancelled,
        )
        .whenComplete(() => completed = true);
    final rejected = expectLater(
      verification,
      throwsA(_failure(MediaContentVerificationFailure.cancelled)),
    );
    await entered.future;
    cancelled = true;
    await cancelEntered.future;
    read.completeError(PlatformException(code: 'VERIFY_CANCELLED'));
    await Future<void>.delayed(Duration.zero);
    expect(completed, isFalse);
    cancelAck.complete(true);
    await rejected;
    expect(completed, isTrue);
    expect(
      calls.where((call) => call.method == 'cancelDocumentVerification'),
      hasLength(1),
    );
  });

  test('verifier close revokes proofs and drains its reads without disposing borrowed library', () async {
    final proof = await verifier.verifyTarget(_target(), expected: _expected);
    final read = Completer<Object?>();
    final entered = Completer<void>();
    final cancelled = Completer<void>();
    final ack = Completer<Object?>();
    respond = (call) {
      if (call.method == 'verifyDocumentContent') {
        entered.complete();
        return read.future;
      }
      if (call.method == 'cancelDocumentVerification') {
        cancelled.complete();
        return ack.future;
      }
      return Future.value(<Object?>[]);
    };
    final recheck = proof.ensureCurrent();
    final rejected = expectLater(
      recheck,
      throwsA(_failure(MediaContentVerificationFailure.cancelled)),
    );
    await entered.future;
    var closed = false;
    final closing = verifier.close().then((_) => closed = true);
    await cancelled.future;
    expect(closed, isFalse);
    await expectLater(
      proof.ensureCurrent(),
      throwsA(_failure(MediaContentVerificationFailure.cancelled)),
    );
    read.completeError(PlatformException(code: 'VERIFY_CANCELLED'));
    ack.complete(true);
    await closing;
    await rejected;
    expect(closed, isTrue);
    expect(await library.persistedTrees(), isEmpty);
  });

  test(
    'library disposal waits for actual verification cancellation confirmation',
    () async {
      final read = Completer<Object?>();
      final entered = Completer<void>();
      final cancelEntered = Completer<void>();
      final ack = Completer<Object?>();
      respond = (call) {
        if (call.method == 'verifyDocumentContent') {
          entered.complete();
          return read.future;
        }
        if (call.method == 'cancelDocumentVerification') {
          cancelEntered.complete();
          return ack.future;
        }
        return Future.value(null);
      };
      final verification = library.verifyDocumentContent(
        Uri.parse(_document),
        expectedSha1: _sha1,
        expectedByteSize: _expected.byteSize,
      );
      final rejected = expectLater(
        verification,
        throwsA(
          isA<AndroidSafException>().having(
            (error) => error.code,
            'code',
            'VERIFY_CANCELLED',
          ),
        ),
      );
      await entered.future;
      var disposed = false;
      final disposal = library.dispose().then((_) => disposed = true);
      await cancelEntered.future;
      expect(disposed, isFalse);
      read.completeError(PlatformException(code: 'VERIFY_CANCELLED'));
      await Future<void>.delayed(Duration.zero);
      expect(disposed, isFalse);
      ack.complete(true);
      await disposal;
      await rejected;
      expect(disposed, isTrue);
    },
  );

  for (final disposeLibrary in [false, true]) {
    test(
      '${disposeLibrary ? 'library disposal' : 'verifier close'} retains an unsettled read after failed cancel and retries the exact operation',
      () async {
        final read = Completer<Object?>();
        final entered = Completer<void>();
        final retryEntered = Completer<void>();
        final retryAck = Completer<Object?>();
        final cancelledIds = <Object?>[];
        respond = (call) {
          if (call.method == 'verifyDocumentContent') {
            entered.complete();
            return read.future;
          }
          if (call.method == 'cancelDocumentVerification') {
            cancelledIds.add((call.arguments as Map)['verificationId']);
            if (cancelledIds.length == 1) {
              return Future.error(
                PlatformException(code: 'VERIFY_CLOSE_FAILED'),
              );
            }
            retryEntered.complete();
            return retryAck.future;
          }
          return Future.value(null);
        };
        var settled = false;
        final verification = verifier
            .verifyTarget(_target(), expected: _expected)
            .whenComplete(() => settled = true);
        final rejected = expectLater(
          verification,
          throwsA(_failure(MediaContentVerificationFailure.cancelled)),
        );
        await entered.future;
        Future<void> close() =>
            disposeLibrary ? library.dispose() : verifier.close();
        await expectLater(
          close(),
          throwsA(
            disposeLibrary
                ? isA<AndroidSafException>().having(
                    (error) => error.code,
                    'code',
                    'VERIFY_CLOSE_FAILED',
                  )
                : _failure(MediaContentVerificationFailure.unavailable),
          ),
        );
        expect(settled, isFalse);
        final retry = close();
        await retryEntered.future;
        expect(cancelledIds, hasLength(2));
        expect(cancelledIds[0], cancelledIds[1]);
        read.completeError(PlatformException(code: 'VERIFY_CANCELLED'));
        retryAck.complete(true);
        await retry;
        await rejected;
        expect(settled, isTrue);
      },
    );
  }

  for (final disposeLibrary in [false, true]) {
    for (final transport in [
      'ENGINE_DETACHED',
      'channel-error',
      'missing-plugin',
    ]) {
      test(
        '${disposeLibrary ? 'library disposal' : 'verifier close'} preserves exact drain after $transport then failed null malformed and missing cancel ACKs',
        () async {
          final cancelledIds = <Object?>[];
          final retryEntered = Completer<void>();
          final retryAck = Completer<Object?>();
          Object? verificationId;
          respond = (call) {
            if (call.method == 'verifyDocumentContent') {
              verificationId = (call.arguments as Map)['verificationId'];
              return Future.error(
                transport == 'missing-plugin'
                    ? MissingPluginException('Lost verification transport')
                    : PlatformException(code: transport),
              );
            }
            if (call.method == 'cancelDocumentVerification') {
              cancelledIds.add((call.arguments as Map)['verificationId']);
              return switch (cancelledIds.length) {
                1 => Future.error(
                  PlatformException(
                    code: 'VERIFY_CLOSE_FAILED',
                    message: _document,
                  ),
                ),
                2 => Future.value(null),
                3 => Future.value('not-a-bool-ACK'),
                4 => Future.value(false),
                _ => (() {
                  retryEntered.complete();
                  return retryAck.future;
                })(),
              };
            }
            return Future.value(null);
          };
          await expectLater(
            verifier.verifyTarget(_target(), expected: _expected),
            throwsA(_failure(MediaContentVerificationFailure.unavailable)),
          );
          expect(verificationId, isNotNull);
          var drained = false;
          final drain = library
              .waitForDocumentVerification(verificationId! as String)
              .then((_) => drained = true);
          Future<void> close() =>
              disposeLibrary ? library.dispose() : verifier.close();
          for (final code in [
            'VERIFY_CLOSE_FAILED',
            'INVALID_RESPONSE',
            'INVALID_RESPONSE',
            'VERIFY_DRAIN_UNCONFIRMED',
          ]) {
            await expectLater(
              close(),
              throwsA(
                disposeLibrary
                    ? isA<AndroidSafException>().having(
                        (error) => error.code,
                        'code',
                        code,
                      )
                    : _failure(MediaContentVerificationFailure.unavailable),
              ),
            );
            expect(drained, isFalse);
          }
          var closed = false;
          final retry = close().then((_) => closed = true);
          await retryEntered.future;
          expect(closed, isFalse);
          expect(drained, isFalse);
          expect(cancelledIds, hasLength(5));
          expect(cancelledIds.every((id) => id == verificationId), isTrue);
          retryAck.complete(true);
          await retry;
          await drain;
          expect(closed, isTrue);
          expect(drained, isTrue);
        },
      );
    }
  }

  test('verifier close sanitizes native provider message and details while preserving retry ownership', () async {
    final read = Completer<Object?>();
    final entered = Completer<void>();
    final cancelledIds = <Object?>[];
    respond = (call) {
      if (call.method == 'verifyDocumentContent') {
        entered.complete();
        return read.future;
      }
      if (call.method == 'cancelDocumentVerification') {
        cancelledIds.add((call.arguments as Map)['verificationId']);
        if (cancelledIds.length == 1) {
          return Future.error(
            PlatformException(
              code: 'VERIFY_CLOSE_FAILED',
              message: 'secret-provider:$_document',
              details: {'path': '/private/provider/audio.flac'},
            ),
          );
        }
        return Future.value(true);
      }
      return Future.value(null);
    };
    final verification = verifier.verifyTarget(_target(), expected: _expected);
    final rejected = expectLater(
      verification,
      throwsA(_failure(MediaContentVerificationFailure.cancelled)),
    );
    await entered.future;
    await expectLater(
      verifier.close(),
      throwsA(
        isA<MediaContentVerificationException>()
            .having(
              (error) => error.failure,
              'failure',
              MediaContentVerificationFailure.unavailable,
            )
            .having(
              (error) => error.toString(),
              'safe message',
              allOf(
                isNot(contains('secret-provider')),
                isNot(contains(_document)),
                isNot(contains('/private/provider')),
              ),
            ),
      ),
    );
    final retry = verifier.close();
    read.completeError(PlatformException(code: 'VERIFY_CANCELLED'));
    await retry;
    await rejected;
    expect(cancelledIds, hasLength(2));
    expect(cancelledIds.first, cancelledIds.last);
  });

  test('uncertain native drains count toward the bounded eight-operation Dart admission cap', () async {
    respond = (call) async {
      if (call.method == 'verifyDocumentContent') {
        throw PlatformException(code: 'ENGINE_DETACHED');
      }
      if (call.method == 'cancelDocumentVerification') return true;
      return null;
    };
    final drains = <Future<void>>[];
    for (var index = 0; index < 8; index++) {
      final id = 'uncertain-$index';
      await expectLater(
        library.verifyDocumentContent(
          Uri.parse(_document),
          expectedSha1: _sha1,
          expectedByteSize: _expected.byteSize,
          verificationId: id,
        ),
        throwsA(
          isA<AndroidSafException>().having(
            (error) => error.code,
            'code',
            'ENGINE_DETACHED',
          ),
        ),
      );
      drains.add(library.waitForDocumentVerification(id));
    }
    await expectLater(
      library.verifyDocumentContent(
        Uri.parse(_document),
        expectedSha1: _sha1,
        expectedByteSize: _expected.byteSize,
        verificationId: 'ninth-not-admitted',
      ),
      throwsA(
        isA<AndroidSafException>().having(
          (error) => error.code,
          'code',
          'VERIFY_BUSY',
        ),
      ),
    );
    expect(
      calls.where((call) => call.method == 'verifyDocumentContent'),
      hasLength(8),
    );
    await library.dispose();
    await Future.wait(drains);
    final cancelledIds = calls
        .where((call) => call.method == 'cancelDocumentVerification')
        .map((call) => (call.arguments as Map)['verificationId'])
        .toSet();
    expect(cancelledIds, {
      for (var index = 0; index < 8; index++) 'uncertain-$index',
    });
  });
}
