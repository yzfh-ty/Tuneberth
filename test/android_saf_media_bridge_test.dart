import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth_android_saf/tuneberth_android_saf.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('test.saf.media.store');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final token = 'a' * 32;
  final digest = 'b' * 40;
  final store = SafNativeStore(
    treeUri: Uri.parse('content://provider/tree/main'),
    rootUri: Uri.parse('content://provider/tree/main/document/root'),
    markerUri: Uri.parse('content://provider/tree/main/document/marker'),
    storeId: 'c' * 32,
    grantPersistedAtMillis: 0,
  );
  final document = SafNativeDocument(
    documentUri: Uri.parse('content://provider/tree/main/document/audio'),
    documentId: 'audio',
    creationId: 'd' * 32,
    storeId: store.storeId,
    ownershipProof: 'e' * 64,
  );

  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  Future<SafNativeFingerprint> verify(AndroidSafMediaStoreBridge bridge) =>
      bridge.verifyMediaDocument(
        operationId: token,
        store: store,
        document: document,
        expectedSha1: digest,
        expectedBytes: 42,
      );

  test(
    'failed resource close remains admitted until cancellation drain succeeds',
    () async {
      var cancellationCalls = 0;
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'verifyMediaDocument') {
          throw PlatformException(
            code: 'STORE_CLOSE_FAILED',
            message: '/private/path is never forwarded',
          );
        }
        if (call.method == 'cancelMediaOperation') {
          cancellationCalls++;
          if (cancellationCalls == 1) {
            throw PlatformException(code: 'STORE_CLOSE_FAILED');
          }
          return null;
        }
        fail('Unexpected method ${call.method}');
      });
      final bridge = AndroidSafMediaStoreBridge(channel: channel);
      await expectLater(
        verify(bridge),
        throwsA(
          isA<AndroidSafMediaStoreException>()
              .having((error) => error.code, 'code', 'STORE_CLOSE_FAILED')
              .having(
                (error) => error.toString().contains('/private'),
                'path redacted',
                false,
              ),
        ),
      );
      await expectLater(
        bridge.close(),
        throwsA(isA<AndroidSafMediaStoreException>()),
      );
      await bridge.close();
      expect(cancellationCalls, 2);
      await expectLater(verify(bridge), throwsStateError);
    },
  );

  test(
    'close waits for cancellation acknowledgement after the operation reply',
    () async {
      final content = Completer<Object?>();
      final cancellation = Completer<Object?>();
      final cancellationRequested = Completer<void>();
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'verifyMediaDocument') return content.future;
        if (call.method == 'cancelMediaOperation') {
          cancellationRequested.complete();
          return cancellation.future;
        }
        fail('Unexpected method ${call.method}');
      });
      final bridge = AndroidSafMediaStoreBridge(channel: channel);
      final verification = verify(bridge);
      final verificationError = expectLater(
        verification,
        throwsA(isA<AndroidSafMediaStoreException>()),
      );
      var closed = false;
      final closing = bridge.close().then((_) => closed = true);
      await cancellationRequested.future;
      content.completeError(PlatformException(code: 'STORE_CANCELLED'));
      await verificationError;
      expect(closed, false);
      cancellation.complete(null);
      await closing;
      expect(closed, true);
    },
  );

  test('writable picker is included in bridge ownership and close', () async {
    final picker = Completer<Object?>();
    String? pickerId;
    messenger.setMockMethodCallHandler(channel, (call) async {
      final arguments = call.arguments as Map;
      if (call.method == 'pickWritableTree') {
        pickerId = arguments['operationId'] as String;
        return picker.future;
      }
      if (call.method == 'cancelMediaOperation') {
        expect(arguments['operationId'], pickerId);
        picker.complete(null);
        return null;
      }
      fail('Unexpected method ${call.method}');
    });
    final bridge = AndroidSafMediaStoreBridge(channel: channel);
    final picking = bridge.pickWritableTree();
    await bridge.close();
    expect(await picking, isNull);
    expect(pickerId, matches(RegExp(r'^[a-f0-9]{32}$')));
  });

  test(
    'content result must match both complete expected fingerprint fields',
    () async {
      messenger.setMockMethodCallHandler(
        channel,
        (call) async => {'sha1': 'f' * 40, 'byteSize': 42},
      );
      final bridge = AndroidSafMediaStoreBridge(channel: channel);
      await expectLater(
        verify(bridge),
        throwsA(
          isA<AndroidSafMediaStoreException>().having(
            (error) => error.code,
            'code',
            'CONTENT_MISMATCH',
          ),
        ),
      );
      await bridge.close();
    },
  );

  test('constructor-built outbound references are validated before native admission', () async {
    var calls = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls++;
      return null;
    });
    final bridge = AndroidSafMediaStoreBridge(channel: channel);
    final malformed = SafNativeStore(
      treeUri: Uri.parse('file:///private/path'),
      rootUri: store.rootUri,
      markerUri: store.markerUri,
      storeId: store.storeId,
      grantPersistedAtMillis: 0,
    );
    await expectLater(
      bridge.recoverMediaStore(operationId: token, store: malformed),
      throwsFormatException,
    );
    expect(calls, 0);
    await bridge.close();
  });

  test(
    'recover cannot replace the requested persistent storage identity',
    () async {
      messenger.setMockMethodCallHandler(
        channel,
        (call) async => {
          ...store.toJson(),
          'rootUri': 'content://provider/tree/main/document/foreign',
        },
      );
      final bridge = AndroidSafMediaStoreBridge(channel: channel);
      await expectLater(
        bridge.recoverMediaStore(operationId: token, store: store),
        throwsFormatException,
      );
      await bridge.close();
    },
  );
}
