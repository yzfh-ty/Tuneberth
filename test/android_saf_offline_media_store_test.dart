import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/features/offline/data/android_saf_offline_media_store.dart';
import 'package:tuneberth/features/offline/data/offline_media_store.dart';
import 'package:tuneberth_android_saf/tuneberth_android_saf.dart';

const _descriptor = OfflineMediaStoreDescriptor(
  kind: OfflineMediaStoreKind.androidSaf,
  storeId: 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
  storageGeneration: 1,
  nativeStore: OfflineNativeStore(
    treeUri: 'content://provider/tree/first',
    rootUri: 'content://provider/tree/first/document/root',
    markerUri: 'content://provider/tree/first/document/marker',
    storeId: 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
    grantPersistedAtMillis: 0,
  ),
);
const _document = OfflineNativeDocument(
  documentUri: 'content://provider/tree/first/document/audio',
  documentId: 'audio',
  creationId: 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb',
  storeId: 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
  ownershipProof: 'native-proof',
);
const _digest = 'cccccccccccccccccccccccccccccccccccccccc';
const _reference = OfflineMediaReference(
  descriptor: _descriptor,
  document: _document,
  byteSize: 42,
  sha1: _digest,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel(AndroidSafMediaStoreBridge.channelName);
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late AndroidSafOfflineMediaStore store;
  setUp(() {
    store = AndroidSafOfflineMediaStore(
      descriptor: _descriptor,
      bridge: AndroidSafMediaStoreBridge(channel: channel),
    );
  });
  tearDown(() async {
    await store.close();
    messenger.setMockMethodCallHandler(channel, null);
  });

  test('observed content mismatch rejects a reference while grant failures preserve it', () async {
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'cancelMediaOperation') {
        return null;
      }
      throw PlatformException(code: 'CONTENT_MISMATCH');
    });
    expect(await store.verifyReference(_reference), isFalse);

    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'cancelMediaOperation') {
        return null;
      }
      throw PlatformException(code: 'GRANT_CHANGED');
    });
    await expectLater(
      store.verifyReference(_reference),
      throwsA(
        isA<OfflineMediaStoreException>().having(
          (error) => error.failure,
          'failure',
          OfflineMediaFailure.unavailable,
        ),
      ),
    );
  });

  test(
    'a successful reply with a different digest cannot publish verified media',
    () async {
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'cancelMediaOperation') {
          return null;
        }
        return {
          'sha1': 'dddddddddddddddddddddddddddddddddddddddd',
          'byteSize': 42,
        };
      });
      await expectLater(
        store.verifyDocument(
          _document,
          expectedBytes: 42,
          expectedSha1: _digest,
        ),
        throwsA(
          isA<OfflineMediaStoreException>().having(
            (error) => error.failure,
            'failure',
            OfflineMediaFailure.invalidContent,
          ),
        ),
      );
    },
  );

  test(
    'malformed provider reply preserves an existing completed reference',
    () async {
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'cancelMediaOperation') {
          return null;
        }
        return {'unexpected': true};
      });
      await expectLater(
        store.verifyReference(_reference),
        throwsA(
          isA<OfflineMediaStoreException>().having(
            (error) => error.failure,
            'failure',
            OfflineMediaFailure.unavailable,
          ),
        ),
      );
    },
  );

  test('withdrawn copy waits for its original I/O and cancellation acknowledgement', () async {
    final opened = Completer<void>();
    final copyResult = Completer<Object?>();
    final cancelEntered = Completer<void>();
    final cancelAck = Completer<Object?>();
    String? copyId;
    messenger.setMockMethodCallHandler(channel, (call) {
      final args = call.arguments as Map;
      if (call.method == 'copyMediaDocument') {
        copyId = args['operationId'] as String;
        opened.complete();
        return copyResult.future;
      }
      if (call.method == 'cancelMediaOperation') {
        expect(args['operationId'], copyId);
        if (!cancelEntered.isCompleted) cancelEntered.complete();
        return cancelAck.future;
      }
      throw StateError('Unexpected operation ${call.method}');
    });
    var withdrawn = false;
    var settled = false;
    final cancellation = StateError('User paused the copy');
    final copy = store.copyVerifiedBody(
      File('private-body'),
      _document,
      expectedBytes: 42,
      expectedSha1: _digest,
      checkCurrent: () {
        if (withdrawn) throw cancellation;
      },
    );
    final rejected = expectLater(copy, throwsA(same(cancellation)));
    final observed = copy.then<void>(
      (_) => settled = true,
      onError: (Object _) => settled = true,
    );
    await opened.future;
    withdrawn = true;
    await cancelEntered.future;
    expect(settled, isFalse);
    copyResult.complete({'sha1': _digest, 'byteSize': 42});
    await Future<void>.delayed(Duration.zero);
    expect(settled, isFalse);
    cancelAck.complete(null);
    await rejected;
    await observed;
    expect(settled, isTrue);
  });

  test(
    'closing waits for provider completion even after cancel was acknowledged',
    () async {
      final opened = Completer<void>();
      final verified = Completer<Object?>();
      final cancelled = Completer<void>();
      messenger.setMockMethodCallHandler(channel, (call) {
        if (call.method == 'verifyMediaDocument') {
          opened.complete();
          return verified.future;
        }
        if (call.method == 'cancelMediaOperation') {
          if (!cancelled.isCompleted) cancelled.complete();
          return Future<Object?>.value();
        }
        throw StateError('Unexpected operation ${call.method}');
      });
      final verification = store.verifyReference(_reference);
      await opened.future;
      var closed = false;
      final closing = store.close().then((_) => closed = true);
      await cancelled.future;
      expect(closed, isFalse);
      verified.complete({'sha1': _digest, 'byteSize': 42});
      await verification;
      await closing;
      expect(closed, isTrue);
    },
  );
}
