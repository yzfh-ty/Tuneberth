import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/core/owner/owner_rpc.dart';
import 'package:tuneberth/core/owner/owner_storage.dart';
import 'package:tuneberth/features/offline/data/android_saf_offline_store_picker.dart';
import 'package:tuneberth/features/offline/domain/android_offline_storage.dart';
import 'package:tuneberth/features/offline/domain/offline_media_store.dart';
import 'package:tuneberth/features/offline/presentation/android_offline_directory_controller.dart';

const _native = OfflineNativeStore(
  treeUri: 'content://provider/tree/music',
  rootUri: 'content://provider/tree/music/document/root',
  markerUri: 'content://provider/tree/music/document/marker',
  storeId: '11111111111111111111111111111111',
  grantPersistedAtMillis: 100,
);
final _descriptor = OfflineMediaStoreDescriptor(
  kind: OfflineMediaStoreKind.androidSaf,
  storeId: _native.storeId,
  storageGeneration: 2,
  nativeStore: _native,
);
AndroidOfflineStorageSnapshot _snapshot({bool planned = false}) =>
    AndroidOfflineStorageSnapshot(
      bootId: 'owner',
      revision: 3,
      storageGeneration: 1,
      active: null,
      pending: planned
          ? AndroidOfflineStoragePlan(
              id: '22222222222222222222222222222222',
              source: null,
              target: _descriptor,
              targetGeneration: 2,
            )
          : null,
      health: AndroidOfflineStorageHealth.ready,
    );

final class _Rpc implements OwnerRpc {
  final calls = <String>[];
  final updates = StreamController<OwnerRpcEvent>.broadcast();
  AndroidOfflineStorageSnapshot state = _snapshot();
  @override
  String get bootId => 'owner';
  @override
  bool get isClosed => false;
  @override
  Stream<OwnerRpcEvent> get events => updates.stream;
  @override
  void directive(String operation, Map<String, Object?> payload) =>
      throw StateError('Device controls must not send account directives');
  @override
  Future<Map<String, Object?>> call(
    String operation,
    Map<String, Object?> payload, {
    void Function(Map<String, Object?>)? onProgress,
    bool Function()? isCancelled,
  }) async {
    calls.add(operation);
    return state.toJson();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'retirement drains picker but a late grant cannot submit a plan',
    () async {
      final rpc = _Rpc();
      final client = OwnerStorageClient(rpc: rpc);
      final grant = Completer<OfflineNativeStore?>();
      final controller = AndroidOfflineDirectoryController(
        client: client,
        pickStore: (_) => grant.future,
      );
      await controller.refresh();
      final selecting = controller.chooseStore();
      var closed = false;
      final closing = controller.close().then((_) => closed = true);
      await Future<void>.delayed(Duration.zero);
      expect(closed, isFalse);
      grant.complete(_native);
      await selecting;
      await closing;
      expect(rpc.calls, ['storage.snapshot']);
      await client.close();
      await rpc.updates.close();
    },
  );

  test('process apply handoff can retire its own controller without waiting on itself', () async {
    final rpc = _Rpc()..state = _snapshot(planned: true);
    final client = OwnerStorageClient(rpc: rpc);
    final controller = AndroidOfflineDirectoryController(
      client: client,
      pickStore: (_) async => null,
    );
    await controller.refresh();
    final applied = Completer<void>();
    final applying = controller.applyPlan(
      throughHost: (expected, planId) async {
        expect(planId, expected.pending!.id);
        await controller.close();
        applied.complete();
      },
    );
    await applied.future.timeout(const Duration(seconds: 1));
    await applying;
    expect(rpc.calls, ['storage.snapshot']);
    await client.close();
    await rpc.updates.close();
  });

  test('same-tree grant renewal preserves original ownership and changes only grant time', () async {
    const channel = MethodChannel(
      'de.tyverse.tuneberth/android_saf_media_store',
    );
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      if (call.method == 'pickWritableTree') {
        return {
          'treeUri': _native.treeUri,
          'name': 'Music',
          'persistedAtMillis': 200,
          'readable': true,
          'writable': true,
        };
      }
      if (call.method == 'recoverMediaStore') {
        return (call.arguments as Map)['store'];
      }
      throw StateError('Unexpected native storage call ${call.method}');
    });
    final picker = AndroidSafOfflineStorePicker();
    addTearDown(() async {
      await picker.close();
      messenger.setMockMethodCallHandler(channel, null);
    });
    final selected = await picker.call(_native);
    expect(selected!.storeId, _native.storeId);
    expect(selected.rootUri, _native.rootUri);
    expect(selected.markerUri, _native.markerUri);
    expect(selected.grantPersistedAtMillis, 200);
    expect(calls.map((call) => call.method), [
      'pickWritableTree',
      'recoverMediaStore',
    ]);
  });
}
