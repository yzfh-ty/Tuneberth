import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/offline/data/offline_download_manager.dart';
import 'package:tuneberth/features/offline/data/offline_media_store.dart';
import 'package:tuneberth/features/offline/domain/offline_download.dart';
import 'package:tuneberth/features/playback/domain/playback_source.dart';

final _bytes = List<int>.generate(4096, (index) => index % 251);
MusicTrack _track([String id = '115:1']) => MusicTrack(
  id: id,
  sourceId: id.substring(4),
  sourceType: MusicSourceType.cloud115,
  title: id,
  fileName: '$id.flac',
  extension: 'flac',
  fileSize: _bytes.length,
  sha1: sha1.convert(_bytes).toString(),
  modifiedAt: 100,
);
OfflineMediaStoreDescriptor _descriptor(
  String token, {
  int generation = 1,
  int grant = 0,
}) => OfflineMediaStoreDescriptor(
  kind: OfflineMediaStoreKind.androidSaf,
  storeId: token * 32,
  storageGeneration: generation,
  nativeStore: OfflineNativeStore(
    treeUri: 'content://provider/tree/$token',
    rootUri: 'content://provider/tree/$token/document/root',
    markerUri: 'content://provider/tree/$token/document/marker',
    storeId: token * 32,
    grantPersistedAtMillis: grant,
  ),
);

final class _Store implements OfflineMediaStore {
  _Store(this.descriptor, {Map<String, List<int>>? bodies})
    : bodies = bodies ?? {};
  @override
  final OfflineMediaStoreDescriptor descriptor;
  final Map<String, List<int>> bodies;
  bool available = true;
  int creates = 0;
  int copies = 0;
  int closeCalls = 0;
  Future<void> Function()? beforeCreateReply;
  Future<void> Function()? beforeCopy;
  bool loseCreateReply = false;
  bool loseDeleteReply = false;
  bool failCloseOnce = false;
  @override
  Future<OfflineMediaStoreHealth> health() async =>
      OfflineMediaStoreHealth(available: available);
  void _available() {
    if (!available) {
      throw const OfflineMediaStoreException(OfflineMediaFailure.unavailable);
    }
  }

  @override
  Future<OfflineNativeDocument> createDocument({
    required String creationId,
    required String extension,
    required int expectedBytes,
    required String expectedSha1,
  }) async {
    _available();
    creates++;
    final document = OfflineNativeDocument(
      documentUri: '${descriptor.nativeStore!.rootUri}/$creationId',
      documentId: creationId,
      creationId: creationId,
      storeId: descriptor.storeId,
      ownershipProof: 'proof-$creationId',
    );
    bodies[document.documentUri] = [];
    await beforeCreateReply?.call();
    if (loseCreateReply) {
      loseCreateReply = false;
      throw const OfflineMediaStoreException(OfflineMediaFailure.unavailable);
    }
    return document;
  }

  @override
  Future<void> copyVerifiedBody(
    File body,
    OfflineNativeDocument document, {
    required int expectedBytes,
    required String expectedSha1,
    void Function()? checkCurrent,
  }) async {
    _available();
    await beforeCopy?.call();
    checkCurrent?.call();
    copies++;
    bodies[document.documentUri] = await body.readAsBytes();
    checkCurrent?.call();
  }

  @override
  Future<OfflineMediaReference> verifyDocument(
    OfflineNativeDocument document, {
    required int expectedBytes,
    required String expectedSha1,
    void Function()? checkCurrent,
  }) async {
    _available();
    checkCurrent?.call();
    final body = bodies[document.documentUri];
    if (body == null ||
        body.length != expectedBytes ||
        sha1.convert(body).toString() != expectedSha1) {
      throw const OfflineMediaStoreException(
        OfflineMediaFailure.invalidContent,
      );
    }
    return OfflineMediaReference(
      descriptor: descriptor,
      document: document,
      byteSize: expectedBytes,
      sha1: expectedSha1,
    );
  }

  @override
  Future<bool> verifyReference(
    OfflineMediaReference reference, {
    void Function()? checkCurrent,
  }) async {
    try {
      await verifyDocument(
        reference.document,
        expectedBytes: reference.byteSize,
        expectedSha1: reference.sha1,
        checkCurrent: checkCurrent,
      );
      return true;
    } on OfflineMediaStoreException catch (error) {
      if (error.failure == OfflineMediaFailure.invalidContent) return false;
      rethrow;
    }
  }

  @override
  Future<void> exportVerifiedBody(
    OfflineMediaReference reference,
    File target, {
    void Function()? checkCurrent,
  }) async {
    if (!await verifyReference(reference, checkCurrent: checkCurrent)) {
      throw const OfflineMediaStoreException(
        OfflineMediaFailure.invalidContent,
      );
    }
    await target.writeAsBytes(
      bodies[reference.document.documentUri]!,
      flush: true,
    );
    checkCurrent?.call();
  }

  @override
  Future<void> removeDocument(OfflineNativeDocument document) async {
    _available();
    bodies.remove(document.documentUri);
    if (loseDeleteReply) {
      loseDeleteReply = false;
      throw const OfflineMediaStoreException(OfflineMediaFailure.unavailable);
    }
  }

  @override
  Future<void> close() async {
    closeCalls++;
    if (failCloseOnce) {
      failCloseOnce = false;
      throw StateError('close blocked');
    }
  }
}

Future<void> _until(bool Function() condition) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) fail('Timed out');
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

void main() {
  late Directory directory;
  late Directory control;
  late List<OfflineDownloadManager> managers;
  late Map<OfflineMediaStoreDescriptor, _Store> stores;
  int requests = 0;
  String? account = 'account';
  int epoch = 0;
  OfflineDownloadManager manager({
    OfflineMediaStoreDescriptor? active,
    int? quota,
    bool permitted = true,
    Future<void> Function(List<MusicTrack>)? catalog,
  }) {
    final router = OfflineMediaStoreRouter(
      initialDescriptor: active,
      createStore: (descriptor) async =>
          stores.putIfAbsent(descriptor, () => _Store(descriptor)),
    );
    final value = OfflineDownloadManager(
      directory: directory,
      accountId: () => account,
      sessionEpoch: () => epoch,
      resolveSource: (track, _) async => PlaybackSource(
        trackId: track.id,
        uri: Uri.parse('https://download.invalid/audio'),
      ),
      clientFactory: () => MockClient((_) async {
        requests++;
        return http.Response.bytes(_bytes, 200);
      }),
      mediaStores: router,
      storageQuotaBytes: quota,
      executionPermitted: permitted,
      onCompletedTracksChanged: catalog,
    );
    managers.add(value);
    return value;
  }

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('media-store-body-');
    control = await Directory.systemTemp.createTemp('media-store-control-');
    managers = [];
    stores = {};
    requests = 0;
    account = 'account';
    epoch = 0;
  });
  tearDown(() async {
    for (final manager in managers) {
      await manager.close();
    }
    await directory.delete(recursive: true);
    await control.delete(recursive: true);
  });

  test('SAF is the verified authority and private body is released after catalog commit', () async {
    final descriptor = _descriptor('a');
    var sawPrivate = false;
    final downloader = manager(
      active: descriptor,
      catalog: (tracks) async {
        if (tracks.isNotEmpty) {
          sawPrivate =
              (await directory
                      .list()
                      .where((entry) => entry.path.endsWith('.part'))
                      .toList())
                  .isNotEmpty;
        }
      },
    );
    await downloader.enqueue(_track());
    await downloader.waitForIdle();
    final entry = downloader.entries.single;
    expect(entry.isComplete, isTrue);
    expect(entry.mediaReference?.descriptor, descriptor);
    expect(sawPrivate, isTrue);
    expect(await File(entry.filePath).exists(), isFalse);
    expect(await File('${entry.filePath}.part').exists(), isFalse);
    expect(downloader.storageCommittedBytes, _bytes.length);
    expect(
      (await downloader.resolveLocalSource(entry.localTrack))?.uri,
      entry.mediaReference!.uri,
    );
    final manifest = jsonDecode(
      await File(p.join(directory.path, 'manifest.json')).readAsString(),
    ) as Map;
    expect(manifest['version'], 3);
    await downloader.close();
    account = null;
    epoch++;
    final restarted = manager(active: descriptor);
    await restarted.initialize();
    expect(restarted.entries.single.isComplete, isTrue);
    expect(
      (await restarted.resolveLocalSource(entry.localTrack))?.uri,
      entry.mediaReference!.uri,
    );
    stores[descriptor]!.available = false;
    expect(await restarted.resolveLocalSource(entry.localTrack), isNull);
    expect(restarted.entries.single.isComplete, isTrue);
  });

  test(
    'pause during creation keeps late ownership and resumes without network',
    () async {
      final descriptor = _descriptor('a');
      final store = stores[descriptor] = _Store(descriptor);
      final gate = Completer<void>();
      store.beforeCreateReply = () => gate.future;
      final downloader = manager(active: descriptor);
      await downloader.enqueue(_track());
      await _until(() => store.creates == 1);
      final paused = downloader.pause(downloader.entries.single.id);
      gate.complete();
      await paused;
      await downloader.waitForIdle();
      final entry = downloader.entries.single;
      expect(entry.isPaused, isTrue);
      expect(entry.promotion?.mediaPublication?.document, isNotNull);
      expect(store.copies, 0);
      expect(downloader.storageCommittedBytes, _bytes.length * 2);
      store.beforeCreateReply = null;
      await downloader.resume(entry.id);
      await downloader.waitForIdle();
      expect(downloader.entries.single.isComplete, isTrue);
      expect(requests, 1);
      expect(store.creates, 1);
    },
  );

  test('unknown creation reply retries with new identity and retains its allocation', () async {
    final descriptor = _descriptor('a');
    final store = stores[descriptor] = _Store(descriptor)
      ..loseCreateReply = true;
    final downloader = manager(active: descriptor);
    await downloader.enqueue(_track());
    await downloader.waitForIdle();
    expect(downloader.entries.single.status, OfflineDownloadStatus.failed);
    final oldCreation =
        downloader.entries.single.promotion!.mediaPublication!.creationId;
    await downloader.retry(downloader.entries.single.id);
    await downloader.waitForIdle();
    final entry = downloader.entries.single;
    expect(entry.isComplete, isTrue);
    expect(store.creates, 2);
    expect(requests, 1);
    expect(entry.mediaReference!.document.creationId, isNot(oldCreation));
    expect(
      entry.retainedMediaPromotions.single.mediaPublication!.creationId,
      oldCreation,
    );
    expect(downloader.storageCommittedBytes, _bytes.length * 2);
    await expectLater(downloader.remove(entry.id), throwsStateError);
    expect(downloader.entries, isNotEmpty);
  });

  test(
    'full private and external copies are reserved before admission',
    () async {
      final descriptor = _descriptor('a');
      final downloader = manager(active: descriptor, quota: _bytes.length);
      await expectLater(downloader.enqueue(_track()), throwsStateError);
      expect(requests, 0);
      expect(downloader.entries, isEmpty);
    },
  );

  test(
    'lost delete reply is retryable without losing catalog identity',
    () async {
      final descriptor = _descriptor('a');
      final downloader = manager(active: descriptor);
      await downloader.enqueue(_track());
      await downloader.waitForIdle();
      final entry = downloader.entries.single;
      stores[descriptor]!.loseDeleteReply = true;
      await expectLater(downloader.remove(entry.id), throwsStateError);
      expect(downloader.entries.single.id, entry.id);
      await downloader.remove(entry.id);
      expect(downloader.entries, isEmpty);
      expect(downloader.storageCommittedBytes, 0);
    },
  );

  test(
    'catalog retry uses verified SAF reference and cleans remaining staging',
    () async {
      final descriptor = _descriptor('a');
      var failing = true;
      final downloader = manager(
        active: descriptor,
        catalog: (tracks) async {
          if (tracks.isNotEmpty && failing) {
            throw StateError('catalog unavailable');
          }
        },
      );
      await downloader.enqueue(_track());
      await downloader.waitForIdle();
      final entry = downloader.entries.single;
      expect(entry.status, OfflineDownloadStatus.failed);
      expect(entry.mediaReference, isNotNull);
      expect(entry.promotion, isNull);
      expect(await File('${entry.filePath}.part').exists(), isTrue);
      failing = false;
      await downloader.retry(entry.id);
      await downloader.waitForIdle();
      expect(downloader.entries.single.isComplete, isTrue);
      expect(requests, 1);
      expect(downloader.storageCommittedBytes, _bytes.length);
    },
  );

  test('corrupt-body repair retains old external document ownership', () async {
    final descriptor = _descriptor('a');
    final downloader = manager(active: descriptor);
    await downloader.enqueue(_track());
    await downloader.waitForIdle();
    final entry = downloader.entries.single;
    final store = stores[descriptor]!;
    store.bodies[entry.mediaReference!.document.documentUri] = List.filled(
      _bytes.length,
      0,
    );
    expect(await downloader.resolveLocalSource(entry.localTrack), isNull);
    await downloader.retry(entry.id);
    await downloader.waitForIdle();
    final repaired = downloader.entries.single;
    expect(repaired.isComplete, isTrue);
    expect(
      repaired.mediaReference!.document,
      isNot(entry.mediaReference!.document),
    );
    expect(
      repaired.retainedMediaPromotions.single.mediaPublication!.document,
      entry.mediaReference!.document,
    );
    expect(downloader.storageCommittedBytes, _bytes.length * 2);
    await downloader.remove(entry.id);
    expect(store.bodies, isEmpty);
  });

  test(
    'failed native close retains directory ownership for exact cleanup retry',
    () async {
      final descriptor = _descriptor('a');
      final downloader = manager(active: descriptor);
      await downloader.enqueue(_track());
      await downloader.waitForIdle();
      stores[descriptor]!.failCloseOnce = true;
      await expectLater(downloader.close(), throwsStateError);
      final rival = manager(active: descriptor);
      await expectLater(rival.initialize(), throwsStateError);
      await rival.close();
      await downloader.close();
      final replacement = manager(active: descriptor);
      await replacement.initialize();
      expect(replacement.entries.single.isComplete, isTrue);
    },
  );

  test('private to SAF to SAF to private migration preserves identity and source copies', () async {
    final downloader = manager();
    await downloader.enqueue(_track());
    await downloader.waitForIdle();
    final entry = downloader.entries.single;
    final first = _descriptor('a');
    final second = _descriptor('b', generation: 2);
    final coordinator = AndroidOfflineMediaStoreCoordinator(
      controlDirectory: control,
    );
    var active = first;
    final result = await coordinator.apply(
      manager: downloader,
      planId: '1' * 32,
      targetDescriptor: first,
      commitActive: (target) async {
        active = target!;
      },
    );
    expect(result.beforeTracks.single.id, result.afterTracks.single.id);
    expect(active, first);
    expect(await File(entry.filePath).exists(), isTrue);
    expect(downloader.storageCommittedBytes, _bytes.length * 2);
    await coordinator.apply(
      manager: downloader,
      planId: '2' * 32,
      targetDescriptor: second,
      commitActive: (target) async {
        active = target!;
      },
    );
    expect(downloader.entries.single.mediaReference!.descriptor, second);
    expect(downloader.storageCommittedBytes, _bytes.length * 3);
    await coordinator.apply(
      manager: downloader,
      planId: '3' * 32,
      targetDescriptor: null,
      commitActive: (_) async {},
    );
    expect(downloader.entries.single.mediaReference, isNull);
    expect(downloader.entries.single.id, entry.id);
    expect(await File(entry.filePath).readAsBytes(), _bytes);
    expect(requests, 1);
    expect(downloader.storageCommittedBytes, _bytes.length * 3);
    await downloader.remove(entry.id);
    expect(downloader.storageCommittedBytes, 0);
  });

  test('same physical store reauthorization fully verifies and changes no document', () async {
    final old = _descriptor('a');
    final downloader = manager(active: old);
    await downloader.enqueue(_track());
    await downloader.waitForIdle();
    final entry = downloader.entries.single;
    final fresh = _descriptor('a', generation: 2, grant: 999);
    stores[old]!.available = false;
    stores[fresh] = _Store(fresh, bodies: stores[old]!.bodies);
    await AndroidOfflineMediaStoreCoordinator(controlDirectory: control).apply(
      manager: downloader,
      planId: '4' * 32,
      targetDescriptor: fresh,
      commitActive: (_) async {},
    );
    expect(downloader.entries.single.mediaReference!.descriptor, fresh);
    expect(
      downloader.entries.single.mediaReference!.document,
      entry.mediaReference!.document,
    );
    expect(stores[fresh]!.creates, 0);
    expect(downloader.storageCommittedBytes, _bytes.length);
  });

  test(
    'cold retry after copy or catalog failure preserves mixed task intents',
    () async {
      final downloader = manager();
      await downloader.enqueue(_track());
      await downloader.waitForIdle();
      await downloader.suspendForSystem();
      await downloader.enqueue(_track('115:2'));
      await downloader.enqueue(_track('115:3'));
      await downloader.pause(downloader.entries.last.id);
      await downloader.enqueue(_track('115:4'));
      await downloader.cancel(downloader.entries.last.id);
      final before = {
        for (final entry in downloader.entries)
          entry.id: (
            entry.intent,
            entry.intentRevision,
            entry.queueOrdinal,
            entry.authorizationGeneration,
          ),
      };
      final target = _descriptor('a');
      final store = stores[target] = _Store(target);
      store.beforeCopy = () async => throw const OfflineMediaStoreException(
        OfflineMediaFailure.unavailable,
      );
      final coordinator = AndroidOfflineMediaStoreCoordinator(
        controlDirectory: control,
      );
      await expectLater(
        coordinator.apply(
          manager: downloader,
          planId: '5' * 32,
          targetDescriptor: target,
          commitActive: (_) async {},
        ),
        throwsA(isA<OfflineMediaStoreException>()),
      );
      expect(downloader.mediaMigrationBlocked, isTrue);
      await downloader.close();
      final restarted = manager(permitted: false);
      store.beforeCopy = null;
      await expectLater(
        AndroidOfflineMediaStoreCoordinator(controlDirectory: control).apply(
          manager: restarted,
          planId: '5' * 32,
          targetDescriptor: target,
          commitActive: (_) async {},
          commitCatalog: (_, _) async =>
              throw StateError('catalog unavailable'),
        ),
        throwsStateError,
      );
      await restarted.close();
      final finalManager = manager(active: target, permitted: false);
      await AndroidOfflineMediaStoreCoordinator(controlDirectory: control)
          .apply(
            manager: finalManager,
            planId: '5' * 32,
            targetDescriptor: target,
            commitActive: (_) async {},
          );
      expect(finalManager.mediaMigrationBlocked, isFalse);
      expect({
        for (final entry in finalManager.entries)
          entry.id: (
            entry.intent,
            entry.intentRevision,
            entry.queueOrdinal,
            entry.authorizationGeneration,
          ),
      }, before);
      expect(finalManager.entries.where((entry) => entry.isComplete).length, 1);
      expect(store.creates, 1);
      expect(requests, 1);
    },
  );
}
