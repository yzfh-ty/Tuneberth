import 'dart:async';

import 'package:flutter/foundation.dart';

import '../core/owner/owner_account.dart';
import '../core/owner/owner_client.dart';
import '../core/owner/owner_downloads.dart';
import '../core/owner/owner_gateway.dart';
import '../core/owner/owner_maintenance.dart';
import '../core/owner/owner_rpc.dart';
import '../core/owner/owner_storage.dart';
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
      account: account,
    );
    final downloads = OfflineOwnerDownloads(
      NativeOfflineOwnerConnection(client),
      reloadCatalog: reloadCatalog,
    );
    return AndroidUiOwner._(
      client,
      account,
      gateway,
      downloads,
      OwnerStorageClient(rpc: client),
    );
  }

  AndroidUiOwner._(
    this.client,
    this.account,
    this.gateway,
    this.downloads,
    this.storage,
  );

  final OwnerClient client;
  final OwnerAccountFacade account;
  final OwnerGatewayFacade gateway;
  final OfflineOwnerDownloads downloads;
  final OwnerStorageClient storage;
  Future<void>? _initialization;
  Future<void>? _activationInitialization;
  Future<void>? _closing;

  Future<void> initialize() {
    if (_closing != null || _activationInitialization != null) {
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
      final status = await OwnerMaintenanceClient(rpc: client).refresh();
      downloadsReady = !status.recoveryRequired && !status.persistentBlocked;
      if (!downloadsReady) debugPrint('数据恢复尚未完成，离线下载暂不可用');
    } catch (_) {
      debugPrint('离线下载恢复状态暂不可用，可在恢复完成后重试');
    }
    try {
      await storage.snapshot(refresh: true);
    } catch (_) {
      debugPrint('离线目录连接暂不可用，可在设置中重试');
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

  /// Strict ordinary-facade startup after the process maintenance connection
  /// has confirmed its exact release ACK. Status cannot establish ownership of
  /// a release attempt, so composition must retain that separate confirmation.
  /// This never refreshes/releases maintenance or replaces this UI connection.
  Future<void> initializeForActivation({String? expectedBootId}) {
    if (_closing != null || _initialization != null) {
      return Future.error(const OwnerUnavailableException());
    }
    final existing = _activationInitialization;
    if (existing != null) return existing;
    final completion = Completer<void>();
    _activationInitialization = completion.future;
    completion.future.ignore();
    unawaited(() async {
      try {
        final maintenance = OwnerMaintenanceClient(rpc: client);
        Future<void> confirmOpen() async {
          if (_closing != null) throw const OwnerUnavailableException();
          final status = await maintenance.status();
          if (_closing != null ||
              status.recoveryRequired ||
              status.persistentBlocked ||
              (expectedBootId != null && client.bootId != expectedBootId)) {
            throw const OwnerUnavailableException();
          }
        }

        await confirmOpen();
        await storage.snapshot(refresh: true);
        await account.initialize();
        await confirmOpen();
        await downloads.refresh();
        await confirmOpen();
        completion.complete();
      } catch (error, stack) {
        completion.completeError(error, stack);
      } finally {
        if (identical(_activationInitialization, completion.future)) {
          _activationInitialization = null;
        }
      }
    }());
    return completion.future;
  }

  /// Called only after the library, player, HTTP and SAF consumers have drained.
  Future<void> close() => _closing ??= _close();

  Future<void> _close() async {
    await _activationInitialization?.catchError((Object _) {});
    try {
      await downloads.detach();
    } finally {
      downloads.dispose();
      gateway.dispose();
      try {
        await account.close();
      } finally {
        try {
          await storage.close();
        } finally {
          await client.close();
        }
      }
    }
  }
}
