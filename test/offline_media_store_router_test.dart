import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/features/offline/data/offline_media_store.dart';

const _first = OfflineMediaStoreDescriptor(
  kind: OfflineMediaStoreKind.androidSaf,
  storeId: 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
  storageGeneration: 1,
  nativeStore: OfflineNativeStore(
    treeUri: 'content://provider/tree/first',
    rootUri: 'content://provider/tree/first/document/root',
    markerUri: 'content://provider/tree/first/document/marker',
    storeId: 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
    grantPersistedAtMillis: 1,
  ),
);
const _second = OfflineMediaStoreDescriptor(
  kind: OfflineMediaStoreKind.androidSaf,
  storeId: 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb',
  storageGeneration: 2,
  nativeStore: OfflineNativeStore(
    treeUri: 'content://provider/tree/second',
    rootUri: 'content://provider/tree/second/document/root',
    markerUri: 'content://provider/tree/second/document/marker',
    storeId: 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb',
    grantPersistedAtMillis: 2,
  ),
);

void main() {
  test(
    'old references keep their original store after changing destination',
    () async {
      final first = _Store(_first);
      final second = _Store(_second);
      var creations = 0;
      final router = OfflineMediaStoreRouter(
        initialDescriptor: _first,
        createStore: (descriptor) async {
          creations++;
          return descriptor == _first ? first : second;
        },
      );
      expect(await router.resolve(_first), same(first));
      await router.activate(_second);
      expect(router.activeDescriptor, _second);
      expect(await router.resolve(_first), same(first));
      expect(await router.resolve(_second), same(second));
      expect(creations, 2);
      await router.close();
      expect(first.closeCalls, 1);
      expect(second.closeCalls, 1);
    },
  );

  test(
    'shutdown waits for an admitted factory and closes its returned owner',
    () async {
      final acquired = Completer<OfflineMediaStore>();
      final store = _Store(_first);
      final router = OfflineMediaStoreRouter(
        createStore: (_) => acquired.future,
      );
      final resolution = router.resolve(_first);
      var closed = false;
      final closing = router.close().then((_) => closed = true);
      await Future<void>.delayed(Duration.zero);
      expect(closed, isFalse);
      await expectLater(router.resolve(_second), throwsStateError);
      acquired.complete(store);
      expect(await resolution, same(store));
      await closing;
      expect(store.closeCalls, 1);
    },
  );

  test(
    'shutdown retries exactly the native owner whose close failed',
    () async {
      final first = _Store(_first);
      final second = _Store(_second)..failuresRemaining = 1;
      final router = OfflineMediaStoreRouter(
        createStore: (descriptor) async =>
            descriptor == _first ? first : second,
      );
      await router.resolve(_first);
      await router.resolve(_second);
      await expectLater(router.close(), throwsStateError);
      expect(first.closeCalls, 1);
      expect(second.closeCalls, 1);
      await router.close();
      expect(first.closeCalls, 1);
      expect(second.closeCalls, 2);
    },
  );

  test(
    'late mismatched factory result cannot lose a failed close owner',
    () async {
      final acquired = Completer<OfflineMediaStore>();
      final wrong = _Store(_second)..failuresRemaining = 1;
      final router = OfflineMediaStoreRouter(
        createStore: (_) => acquired.future,
      );
      final resolution = router.resolve(_first);
      final rejected = expectLater(resolution, throwsStateError);
      final closing = router.close();
      acquired.complete(wrong);
      await rejected;
      await closing;
      expect(wrong.closeCalls, 2);
    },
  );

  test(
    'unavailable factory is retried without replacing another store',
    () async {
      var calls = 0;
      final store = _Store(_first);
      final router = OfflineMediaStoreRouter(
        createStore: (_) async {
          if (++calls == 1) throw StateError('Provider unavailable');
          return store;
        },
      );
      await expectLater(router.resolve(_first), throwsStateError);
      expect(await router.resolve(_first), same(store));
      expect(calls, 2);
      await router.close();
    },
  );
}

class _Store implements OfflineMediaStore {
  _Store(this.descriptor);
  @override
  final OfflineMediaStoreDescriptor descriptor;
  int closeCalls = 0;
  int failuresRemaining = 0;

  @override
  Future<void> close() async {
    closeCalls++;
    if (failuresRemaining > 0) {
      failuresRemaining--;
      throw StateError('Native close not acknowledged');
    }
  }

  @override
  Future<OfflineMediaStoreHealth> health() async =>
      const OfflineMediaStoreHealth(available: true);

  @override
  Future<OfflineNativeDocument> createDocument({
    required String creationId,
    required String extension,
    required int expectedBytes,
    required String expectedSha1,
  }) => throw UnsupportedError('Not used by routing');

  @override
  Future<void> copyVerifiedBody(
    File body,
    OfflineNativeDocument document, {
    required int expectedBytes,
    required String expectedSha1,
    void Function()? checkCurrent,
  }) => throw UnsupportedError('Not used by routing');

  @override
  Future<void> exportVerifiedBody(
    OfflineMediaReference reference,
    File target, {
    void Function()? checkCurrent,
  }) => throw UnsupportedError('Not used by routing');

  @override
  Future<void> removeDocument(OfflineNativeDocument document) =>
      throw UnsupportedError('Not used by routing');

  @override
  Future<OfflineMediaReference> verifyDocument(
    OfflineNativeDocument document, {
    required int expectedBytes,
    required String expectedSha1,
    void Function()? checkCurrent,
  }) => throw UnsupportedError('Not used by routing');

  @override
  Future<bool> verifyReference(
    OfflineMediaReference reference, {
    void Function()? checkCurrent,
  }) => throw UnsupportedError('Not used by routing');
}
