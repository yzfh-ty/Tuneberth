import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/offline/data/android_saf_offline_media_store.dart';
import 'package:tuneberth/features/offline/data/offline_download_manager.dart';
import 'package:tuneberth/features/offline/data/offline_media_store.dart';
import 'package:tuneberth/features/playback/domain/playback_source.dart';
import 'package:tuneberth_android_saf/tuneberth_android_saf.dart';

const _original = OfflineNativeStore(
  treeUri: 'content://provider/tree/first',
  rootUri: 'content://provider/tree/first/document/root',
  markerUri: 'content://provider/tree/first/document/marker',
  storeId: 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
  grantPersistedAtMillis: 0,
);
const _descriptor = OfflineMediaStoreDescriptor(
  kind: OfflineMediaStoreKind.androidSaf,
  storeId: 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
  storageGeneration: 1,
  nativeStore: _original,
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
OfflineNativeStore _native({
  String? tree,
  String? root,
  String? marker,
  String? id,
  int grant = 999,
}) => OfflineNativeStore(
  treeUri: tree ?? _original.treeUri,
  rootUri: root ?? _original.rootUri,
  markerUri: marker ?? _original.markerUri,
  storeId: id ?? _original.storeId,
  grantPersistedAtMillis: grant,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel(AndroidSafMediaStoreBridge.channelName);
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test('current durable grant verifies an original reference without rebinding its identity', () async {
    var binding = _original;
    final grants = <int>[];
    final store = AndroidSafOfflineMediaStore(
      descriptor: _descriptor,
      bridge: AndroidSafMediaStoreBridge(channel: channel),
      effectiveNativeStore: () => binding,
    );
    addTearDown(store.close);
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'cancelMediaOperation') return null;
      final args = call.arguments as Map;
      final native = OfflineNativeStore.fromJson(args['store']);
      grants.add(native.grantPersistedAtMillis);
      if (call.method == 'recoverMediaStore') return native.toJson();
      expect(call.method, 'verifyMediaDocument');
      expect(args['expectedSha1'], _digest);
      expect(args['expectedBytes'], 42);
      return {'sha1': _digest, 'byteSize': 42};
    });
    expect((await store.health()).available, isTrue);
    binding = _native();
    expect((await store.health()).available, isTrue);
    final verified = await store.verifyDocument(
      _document,
      expectedBytes: 42,
      expectedSha1: _digest,
    );
    expect(verified, _reference);
    expect(store.descriptor, _descriptor);
    expect(grants, [0, 999, 999]);
  });

  test(
    'grant bindings cannot replace the tree root marker store or provider',
    () async {
      final invalid = [
        _native(tree: 'content://provider/tree/second'),
        _native(root: 'content://provider/tree/first/document/other-root'),
        _native(marker: 'content://provider/tree/first/document/other-marker'),
        _native(id: 'dddddddddddddddddddddddddddddddd'),
        _native(tree: 'content://another-provider/tree/first'),
        _native(grant: -1),
      ];
      var nativeCalls = 0;
      messenger.setMockMethodCallHandler(channel, (_) async {
        nativeCalls++;
        return null;
      });
      for (final binding in invalid) {
        final store = AndroidSafOfflineMediaStore(
          descriptor: _descriptor,
          bridge: AndroidSafMediaStoreBridge(channel: channel),
          effectiveNativeStore: () => binding,
        );
        expect((await store.health()).available, isFalse);
        await expectLater(
          store.verifyReference(_reference),
          throwsA(
            isA<OfflineMediaStoreException>().having(
              (error) => error.failure,
              'failure',
              OfflineMediaFailure.invalidOwnership,
            ),
          ),
        );
        await store.close();
      }
      expect(nativeCalls, 0);
    },
  );

  test('a copied migration resumes its original plan after mid-operation reauthorization', () async {
    final directory = await Directory.systemTemp.createTemp(
      'media-binding-body-',
    );
    final control = await Directory.systemTemp.createTemp(
      'media-binding-control-',
    );
    addTearDown(() async {
      await directory.delete(recursive: true);
      await control.delete(recursive: true);
    });
    final bytes = List<int>.generate(2048, (index) => index % 251);
    final digest = sha1.convert(bytes).toString();
    final track = MusicTrack(
      id: '115:1',
      sourceId: '1',
      sourceType: MusicSourceType.cloud115,
      title: 'one',
      extension: 'flac',
      fileName: 'one.flac',
      fileSize: bytes.length,
      sha1: digest,
    );
    var effective = _original;
    var actualGrant = 0;
    var copyInterrupted = false;
    var creations = 0;
    var requests = 0;
    final bodies = <String, List<int>>{};
    final copiedGrants = <int>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'cancelMediaOperation') return null;
      final args = call.arguments as Map;
      final native = OfflineNativeStore.fromJson(args['store']);
      if (native.grantPersistedAtMillis != actualGrant) {
        throw PlatformException(code: 'GRANT_CHANGED');
      }
      if (call.method == 'recoverMediaStore') return native.toJson();
      if (call.method == 'createMediaDocument') {
        creations++;
        final creation = args['creationId'] as String;
        final document = OfflineNativeDocument(
          documentUri: '${native.rootUri}/$creation',
          documentId: creation,
          creationId: creation,
          storeId: native.storeId,
          ownershipProof: 'proof-$creation',
        );
        bodies[document.documentUri] = [];
        return document.toJson();
      }
      final document = OfflineNativeDocument.fromJson(args['document']);
      if (call.method == 'copyMediaDocument') {
        copiedGrants.add(native.grantPersistedAtMillis);
        if (!copyInterrupted) {
          copyInterrupted = true;
          actualGrant = 999;
          throw PlatformException(code: 'GRANT_CHANGED');
        }
        bodies[document.documentUri] = await File(
          args['privateSourcePath'] as String,
        ).readAsBytes();
      }
      final body = bodies[document.documentUri]!;
      if (body.length != args['expectedBytes'] ||
          sha1.convert(body).toString() != args['expectedSha1']) {
        throw PlatformException(code: 'CONTENT_MISMATCH');
      }
      return {'sha1': digest, 'byteSize': body.length};
    });
    OfflineDownloadManager openManager() => OfflineDownloadManager(
      directory: directory,
      mediaStores: OfflineMediaStoreRouter(
        createStore: (descriptor) async => AndroidSafOfflineMediaStore(
          descriptor: descriptor,
          bridge: AndroidSafMediaStoreBridge(channel: channel),
          effectiveNativeStore: () => effective,
        ),
      ),
      accountId: () => 'account',
      sessionEpoch: () => 0,
      resolveSource: (track, _) async => PlaybackSource(
        trackId: track.id,
        uri: Uri.parse('https://download.invalid/audio'),
      ),
      clientFactory: () => MockClient((_) async {
        requests++;
        return http.Response.bytes(bytes, 200);
      }),
    );
    final manager = openManager();
    addTearDown(manager.close);
    await manager.enqueue(track);
    await manager.waitForIdle();
    const plan = '11111111111111111111111111111111';
    final coordinator = AndroidOfflineMediaStoreCoordinator(
      controlDirectory: control,
    );
    await expectLater(
      coordinator.apply(
        manager: manager,
        planId: plan,
        targetDescriptor: _descriptor,
        commitActive: (_) async {},
      ),
      throwsA(isA<OfflineMediaStoreException>()),
    );
    expect(manager.mediaMigrationBlocked, isTrue);
    expect(manager.entries.single.mediaReference, isNull);
    await manager.close();
    effective = _native();
    final restarted = openManager();
    addTearDown(restarted.close);
    final result =
        await AndroidOfflineMediaStoreCoordinator(controlDirectory: control)
            .apply(
              manager: restarted,
              planId: plan,
              targetDescriptor: _descriptor,
              commitActive: (_) async {},
            );
    final entry = restarted.entries.single;
    expect(entry.isComplete, isTrue);
    expect(restarted.mediaMigrationBlocked, isFalse);
    expect(entry.mediaReference!.descriptor, _descriptor);
    expect(result.activeDescriptor, _descriptor);
    expect(
      entry.mediaReference!.descriptor.nativeStore!.grantPersistedAtMillis,
      0,
    );
    expect(copiedGrants, [0, 999]);
    expect(creations, 1);
    expect(requests, 1);
    final journal = jsonDecode(
      await File(p.join(control.path, 'android-media-migration.json'))
          .readAsString(),
    ) as Map;
    expect(journal['planId'], plan);
    expect(journal['target'], _descriptor.toJson());
  });
}
