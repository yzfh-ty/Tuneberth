import 'dart:async';

import 'package:flutter/foundation.dart';

import '../core/owner/owner_account.dart';
import '../core/owner/owner_client.dart';
import '../core/owner/owner_downloads.dart';
import '../core/owner/owner_gateway.dart';
import '../core/owner/owner_rpc.dart';
import '../features/offline/data/offline_owner_downloads.dart';

/// One UI lease shared by account, cloud playback and download projections.
/// Releasing this graph never closes the headless owner or cancels its work.
final class AndroidUiOwner {
  factory AndroidUiOwner({
    required String initialAppId,
    required Future<void> Function(int minimumRevision) reloadCatalog,
    OwnerTransport? transport,
  }) {
    final client = OwnerClient(
      transport: transport ?? MethodChannelOwnerTransport(),
    );
    final account = OwnerAccountFacade(rpc: client, initialAppId: initialAppId);
    final gateway = OwnerGatewayFacade(
      rpc: client,
      sessionEpoch: () => account.sessionEpoch,
    );
    final downloads = OfflineOwnerDownloads(
      NativeOfflineOwnerConnection(client),
      reloadCatalog: reloadCatalog,
    );
    return AndroidUiOwner._(client, account, gateway, downloads);
  }

  AndroidUiOwner._(this.client, this.account, this.gateway, this.downloads);

  final OwnerClient client;
  final OwnerAccountFacade account;
  final OwnerGatewayFacade gateway;
  final OfflineOwnerDownloads downloads;
  Future<void>? _initialization;
  Future<void>? _closing;

  Future<void> initialize() {
    if (_closing != null) {
      return Future.error(const OwnerUnavailableException());
    }
    // Keep subscriptions/facades, but let a later explicit initialization retry
    // a temporarily blocked owner on the same connection.
    return _initialization ??= _initialize().whenComplete(
      () => _initialization = null,
    );
  }

  Future<void> _initialize() async {
    var downloadsReady = false;
    try {
      // Startup preference recovery may have completed after a system job
      // already attached a cold, fenced owner. Explicitly reopen that same
      // owner before asking either facade for download state.
      final status = await client.call('maintenance.refresh', const {});
      if (status.length != 2 ||
          status['recoveryRequired'] is! bool ||
          status['persistentBlocked'] is! bool) {
        throw const OwnerProtocolException();
      }
      downloadsReady =
          status['recoveryRequired'] == false &&
          status['persistentBlocked'] == false;
      if (!downloadsReady) debugPrint('数据恢复尚未完成，离线下载暂不可用');
    } catch (_) {
      debugPrint('离线下载恢复状态暂不可用，可在恢复完成后重试');
    }
    try {
      await account.initialize();
    } catch (_) {
      debugPrint('115 账号连接暂不可用，可在设置中重试');
    }
    if (!downloadsReady) return;
    try {
      await downloads.refresh();
    } catch (_) {
      // Authorization generation may still be restoring in the owner. Keep
      // this subscribed facade so a later account/download event recovers it.
      debugPrint('离线下载连接尚未就绪，将在账号恢复后刷新');
    }
  }

  /// Called only after the library, player, HTTP and SAF consumers have drained.
  Future<void> close() => _closing ??= _close();

  Future<void> _close() async {
    try {
      await downloads.detach();
    } finally {
      downloads.dispose();
      gateway.dispose();
      try {
        await account.close();
      } finally {
        await client.close();
      }
    }
  }
}
