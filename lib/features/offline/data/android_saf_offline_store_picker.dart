import 'package:tuneberth_android_saf/tuneberth_android_saf.dart';

import '../domain/offline_media_store.dart';

/// UI-owned grant chooser. The Owner still verifies and owns its saved plan.
final class AndroidSafOfflineStorePicker {
  AndroidSafOfflineStorePicker({AndroidSafMediaStoreBridge? bridge})
    : _bridge = bridge ?? AndroidSafMediaStoreBridge();

  final AndroidSafMediaStoreBridge _bridge;

  /// A recovery picker cannot replace the immutable migration destination.
  Future<OfflineNativeStore?> renew(OfflineNativeStore expectedStore) async {
    final selected = await _bridge.pickWritableTree(
      initialUri: Uri.parse(expectedStore.treeUri),
    );
    if (selected == null) return null;
    if (selected.treeUri.toString() != expectedStore.treeUri) {
      throw const FormatException('请选择迁移计划原有的目录');
    }
    final renewed = OfflineNativeStore(
      treeUri: expectedStore.treeUri,
      rootUri: expectedStore.rootUri,
      markerUri: expectedStore.markerUri,
      storeId: expectedStore.storeId,
      grantPersistedAtMillis: selected.persistedAtMillis,
    );
    final result = OfflineNativeStore.fromJson(
      (await _bridge.recoverMediaStore(
        operationId: AndroidSafMediaStoreBridge.newOperationId(),
        store: SafNativeStore.fromJson(renewed.toJson()),
      )).toJson(),
    );
    if (result != renewed) {
      throw const FormatException('Reauthorized store identity changed');
    }
    return result;
  }

  Future<OfflineNativeStore?> call(OfflineNativeStore? currentStore) async {
    final selected = await _bridge.pickWritableTree(
      initialUri: currentStore == null ? null : Uri.parse(currentStore.treeUri),
    );
    if (selected == null) return null;
    final operationId = AndroidSafMediaStoreBridge.newOperationId();
    final SafNativeStore native;
    if (currentStore != null &&
        selected.treeUri.toString() == currentStore.treeUri) {
      final renewed = OfflineNativeStore(
        treeUri: currentStore.treeUri,
        rootUri: currentStore.rootUri,
        markerUri: currentStore.markerUri,
        storeId: currentStore.storeId,
        grantPersistedAtMillis: selected.persistedAtMillis,
      );
      native = await _bridge.recoverMediaStore(
        operationId: operationId,
        store: SafNativeStore.fromJson(renewed.toJson()),
      );
      if (OfflineNativeStore.fromJson(native.toJson()) != renewed) {
        throw const FormatException('Reauthorized store identity changed');
      }
    } else {
      native = await _bridge.prepareMediaStore(
        operationId: operationId,
        treeUri: selected.treeUri,
        storeId: AndroidSafMediaStoreBridge.newOperationId(),
        grantPersistedAtMillis: selected.persistedAtMillis,
      );
    }
    return OfflineNativeStore.fromJson(native.toJson());
  }

  Future<void> close() => _bridge.close();
}
