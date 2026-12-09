import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/core/owner/owner_downloads.dart';
import 'package:tuneberth/core/owner/owner_model_codec.dart';
import 'package:tuneberth/core/owner/owner_rpc.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/offline/domain/offline_media_store.dart';

const _native = OfflineNativeStore(
  treeUri: 'content://provider/tree/music',
  rootUri: 'content://provider/tree/music/document/root',
  markerUri: 'content://provider/tree/music/document/marker',
  storeId: '11111111111111111111111111111111',
  grantPersistedAtMillis: 100,
);
final _reference = OfflineMediaReference(
  descriptor: OfflineMediaStoreDescriptor(
    kind: OfflineMediaStoreKind.androidSaf,
    storeId: _native.storeId,
    storageGeneration: 2,
    nativeStore: _native,
  ),
  document: OfflineNativeDocument(
    documentUri: 'content://provider/tree/music/document/audio',
    documentId: 'audio',
    creationId: '22222222222222222222222222222222',
    storeId: _native.storeId,
    ownershipProof: 'fixture-proof',
  ),
  byteSize: 10,
  sha1: '1111111111111111111111111111111111111111',
);
final _entry = <String, Object?>{
  'id': 'body',
  'accountId': 'owner',
  'authorizationGeneration': 1,
  'track': OwnerModelCodec.track(
    const MusicTrack(
      id: '115:body',
      sourceId: 'body',
      sourceType: MusicSourceType.cloud115,
      title: 'Body',
      extension: 'flac',
    ),
  ),
  'status': 'completed',
  'intent': 'running',
  'intentRevision': 1,
  'queueOrdinal': 1,
  'executionAttempt': 1,
  'filePath': '/private/body.flac',
  'receivedBytes': 10,
  'totalBytes': 10,
  'errorMessage': null,
  'contentSha1': _reference.sha1,
  'systemInterrupted': false,
  'mediaReference': _reference.toJson(),
};

final class _Rpc implements OwnerRpc {
  _Rpc(this.entry);
  final Map<String, Object?> entry;
  @override
  String get bootId => 'owner';
  @override
  bool get isClosed => false;
  @override
  Stream<OwnerRpcEvent> get events => const Stream.empty();
  @override
  void directive(String operation, Map<String, Object?> payload) {}
  @override
  Future<Map<String, Object?>> call(
    String operation,
    Map<String, Object?> payload, {
    void Function(Map<String, Object?>)? onProgress,
    bool Function()? isCancelled,
  }) async => {
    'snapshotId': 'snapshot',
    'identity': {
      'bootId': 'owner',
      'authorizationGeneration': 1,
      'accountId': null,
    },
    'revision': 1,
    'catalogRevision': 1,
    'offset': 0,
    'totalEntries': 1,
    'entries': [entry],
    'storageQuotaBytes': null,
    'storageCommittedBytes': 10,
  };
}

void main() {
  test('owner download projection preserves strict SAF reference and playable localTrack URI', () async {
    final connection = NativeOfflineOwnerConnection(_Rpc(_entry));
    addTearDown(connection.detach);
    final projected = (await connection.readPage()).entries.single;
    expect(projected.mediaReference, _reference);
    expect(projected.localTrack.filePath, _reference.document.documentUri);
    expect(projected.filePath, '/private/body.flac');
  });

  test(
    'private completed bodies transmit an explicit null reference',
    () async {
      final connection = NativeOfflineOwnerConnection(
        _Rpc({..._entry, 'mediaReference': null}),
      );
      addTearDown(connection.detach);
      expect(
        (await connection.readPage()).entries.single.localTrack.filePath,
        '/private/body.flac',
      );
    },
  );

  test(
    'media wire refuses missing reference field and mismatched size or digest',
    () async {
      final missing = {..._entry}..remove('mediaReference');
      for (final value in [
        missing,
        {..._entry, 'receivedBytes': 11},
        {..._entry, 'contentSha1': '2222222222222222222222222222222222222222'},
      ]) {
        final connection = NativeOfflineOwnerConnection(_Rpc(value));
        await expectLater(
          connection.readPage(),
          throwsA(isA<OwnerProtocolException>()),
        );
        await connection.detach();
      }
    },
  );
}
