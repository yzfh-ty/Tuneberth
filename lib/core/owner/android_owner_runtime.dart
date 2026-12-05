import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart' as sqflite;
import 'package:tuneberth_android_owner/tuneberth_android_owner.dart';

import '../../features/library/data/cloud_audio_metadata_reader.dart';
import '../../features/library/domain/music_track.dart';
import '../../features/offline/data/offline_download_manager.dart';
import '../../features/offline/data/offline_owner_endpoint.dart';
import '../../features/offline/domain/offline_owner_protocol.dart';
import '../auth/android_token_store.dart';
import '../auth/auth_session.dart';
import '../auth/token_store.dart';
import '../network/open115_client.dart';
import '../network/open115_gateway.dart';
import '../storage/app_preferences.dart';
import '../storage/music_database.dart';
import 'owner_account.dart';
import 'owner_downloads.dart';
import 'owner_download_authority.dart';
import 'owner_gateway.dart';
import 'owner_rpc.dart';
import 'owner_runtime_activity.dart';
import 'owner_wire.dart';

const _runtimeChannel = MethodChannel('tuneberth/owner_runtime');

/// Called only by the retained root entry point. Native installs this channel
/// and its explicit plugin whitelist before executing Dart. Paths come from
/// the application context, so a cold engine never needs a picker or JNI path
/// provider, an Activity, or an audio-service plugin.
Future<void> runAndroidOwnerRuntime() async {
  WidgetsFlutterBinding.ensureInitialized();
  initializeAndroidOwnerPlugins();
  AndroidOwnerRuntime? runtime;
  try {
    final context = OwnerWire.object(
      await _runtimeChannel.invokeMethod<Object?>('context'),
    );
    if (context['v'] is! int || context['v'] != 1 || context.length != 4) {
      throw const OwnerProtocolException();
    }
    final bootId = OwnerWire.text(context, 'bootId');
    final filesPath = OwnerWire.text(context, 'filesPath', max: 4096);
    final cachePath = OwnerWire.text(context, 'cachePath', max: 4096);
    if (!p.isAbsolute(filesPath) || !p.isAbsolute(cachePath)) {
      throw const OwnerProtocolException();
    }
    // Set the method-channel factory explicitly. Engine root-isolate startup
    // may also run the generated Dart factories; it does not register native
    // audio/picker plugins on this explicitly whitelisted native engine.
    sqflite.databaseFactory = sqflite.databaseFactorySqflitePlugin;
    runtime = await AndroidOwnerRuntime.open(
      bootId: bootId,
      directory: Directory(filesPath),
    );
    final owner = runtime;
    _runtimeChannel.setMethodCallHandler((call) async {
      switch (call.method) {
        case 'exchange':
          final arguments = OwnerWire.object(call.arguments);
          if (arguments.length != 2 || arguments['frame'] is! String) {
            throw const OwnerProtocolException();
          }
          return owner.server.exchange(
            OwnerWire.text(arguments, 'connectionId'),
            arguments['frame']! as String,
          );
        case 'detach':
          if (call.arguments is! String) throw const OwnerProtocolException();
          final id = call.arguments as String;
          await owner.server.detach(id);
          owner.accountHandler.detach(id);
          await owner.downloadHandler.detach(id);
          return null;
        case 'drain':
          await owner.close();
          return null;
        default:
          throw const OwnerProtocolException();
      }
    });
    // Start under a confirmed execution reference while native still retains
    // its startup/pending-attach references. Drain also awaits this operation.
    owner.startRestoration();
    await owner._activity.flush();
    await _runtimeChannel.invokeMethod<void>('ready');
  } catch (_) {
    try {
      await runtime?.close();
    } catch (_) {}
    try {
      await _runtimeChannel.invokeMethod<void>('failed');
    } catch (_) {}
  }
}

/// Sole Android account/download composition. The UI never constructs this
/// graph and cannot close it through its account or download facades.
final class AndroidOwnerRuntime {
  AndroidOwnerRuntime._({
    required this.bootId,
    required this.preferences,
    required this.database,
    required this.client,
    required this.account,
    required this.gateway,
    required this.downloads,
    required this.authority,
  });
  final String bootId;
  final AppPreferences preferences;
  final MusicDatabase database;
  final Open115Client client;
  final AuthSession account;
  final Open115Gateway gateway;
  final OfflineDownloadManager downloads;
  final OwnerDownloadAuthority authority;
  late final OwnerAccountHandler accountHandler;
  late final OwnerGatewayHandler gatewayHandler;
  late final OwnerDownloadsHandler downloadHandler;
  late final OfflineOwnerEndpoint endpoint;
  late final OwnerWireServer server;
  late final OwnerRuntimeActivity _activity;
  bool _closing = false;
  Future<void>? _closingOperation;
  Future<void> _permit = Future.value();
  Future<void>? _restoration;

  static Future<AndroidOwnerRuntime> open({
    required String bootId,
    required Directory directory,
    AppPreferences? preferences,
    Open115Client? client,
    TokenStore? tokenStore,
  }) async {
    preferences ??= await AppPreferences.load();
    final database = await MusicDatabase.open(
      customPath: p.join(directory.path, 'tuneberth_library.db'),
    );
    client ??= Open115Client();
    final account = AuthSession(
      tokenStore: tokenStore ?? AndroidTokenStore(),
      client: client,
      appId: preferences.open115AppId,
    );
    final authority = OwnerDownloadAuthority()..observe(account);
    final gateway = Open115Gateway(
      authSession: account,
      client: client,
      metadataReader: CloudAudioMetadataReader(
        cacheDirectory: Directory(p.join(directory.path, 'cloud_metadata')),
      ),
    );
    final downloads = OfflineDownloadManager(
      directory: Directory(p.join(directory.path, 'offline_audio')),
      requireCatalogSync: true,
      executionPermitted: false,
      storageQuotaBytes: preferences.offlineStorageQuotaBytes,
      saveStorageQuota: preferences.setOfflineStorageQuotaBytes,
      accountId: () => authority.identity.accountId,
      sessionEpoch: () => account.sessionEpoch,
      authorizationGeneration: () => account.authorizationGeneration,
      resolveSource: (track, forceRefresh) {
        gateway.registerKnownTrack(track);
        return gateway.resolvePlayback(
          track.id,
          pickCode: track.pickCode,
          forceRefresh: forceRefresh,
        );
      },
      onCompletedTracksChanged: (tracks) =>
          database.syncTracksForSource(MusicSourceType.offline, tracks),
    );
    final runtime = AndroidOwnerRuntime._(
      bootId: bootId,
      preferences: preferences,
      database: database,
      client: client,
      account: account,
      gateway: gateway,
      downloads: downloads,
      authority: authority,
    );
    runtime._wire();
    try {
      await downloads.initialize();
      runtime._downloadsChanged();
      await runtime._activity.flush();
      return runtime;
    } catch (_) {
      try {
        await runtime.close();
      } catch (_) {}
      rethrow;
    }
  }

  void _wire() {
    _activity = OwnerRuntimeActivity(
      report: (active) => _runtimeChannel.invokeMethod<void>('active', active),
      onFailure: () {
        // An uncertain execution reference cannot authorize a second runtime.
        unawaited(
          _runtimeChannel
              .invokeMethod<void>('failed')
              .catchError((Object _) {}),
        );
      },
    );
    server = OwnerWireServer(
      bootId: bootId,
      dispatch: _dispatch,
      sendEvent: (id, frame) {
        unawaited(
          _runtimeChannel
              .invokeMethod<void>('event', {'connectionId': id, 'frame': frame})
              .catchError((Object _) {}),
        );
      },
    );
    gatewayHandler = OwnerGatewayHandler(gateway: gateway);
    endpoint = OfflineOwnerEndpoint(
      downloads: downloads,
      identity: () {
        final generation = account.authorizationGeneration;
        if (generation == null) throw const OwnerUnavailableException();
        return OfflineOwnerIdentity(
          bootId: bootId,
          authorizationGeneration: generation,
          accountId: authority.identity.accountId,
        );
      },
      catalogRevision: database.getCatalogRevision,
    );
    downloadHandler = OwnerDownloadsHandler(
      endpoint: endpoint,
      emit: (id, event) => server.emit(event, connectionId: id),
    );
    account.addListener(_accountChanged);
    // Authority must update before publishing the account invalidation which
    // can make another isolate immediately request a download snapshot.
    accountHandler = OwnerAccountHandler(
      account: account,
      saveAppId: preferences.setOpen115AppId,
      emitEvent: server.emit,
    );
    downloads.addListener(_downloadsChanged);
  }

  Future<Map<String, Object?>> _dispatch(
    String operation,
    Map<String, Object?> payload,
    OwnerCallContext context,
  ) {
    if (_closing) return Future.error(const OwnerUnavailableException());
    for (final handler in <OwnerRpcHandler>[
      accountHandler,
      gatewayHandler,
      downloadHandler,
    ]) {
      if (handler.accepts(operation)) {
        return _activity.run(() => handler.handle(operation, payload, context));
      }
    }
    return Future.error(const OwnerProtocolException());
  }

  void startRestoration() {
    if (_closing || _restoration != null) return;
    _restoration = _activity.run(() async {
      if (!_closing) await account.restore();
    });
    unawaited(_restoration!.catchError((Object _) {}));
  }

  void _accountChanged() {
    if (_closing) return;
    if (authority.observe(account)) {
      downloads.cancelForSessionChange();
    }
    endpoint.authorityChanged();
    final identity = authority.identity;
    // A suspension revokes synchronously; the queued tail only awaits its
    // actual drain. Transient restoring of the same authority keeps its permit.
    final suspension = identity.accountId == null || identity.generation == null
        ? downloads.suspendForSystem()
        : null;
    unawaited(suspension?.catchError((Object _) {}));
    // Acquire synchronously inside the account notification, while its caller
    // still owns a dispatch/restoration reference. The native ACK precedes
    // granting permission, and the hold lasts through any admission/storage IO.
    final previous = _permit;
    _permit = _activity.run(() async {
      await previous.catchError((Object _) {});
      if (_closing || identity != authority.identity) return;
      final accountId = identity.accountId;
      final generation = identity.generation;
      if (accountId == null || generation == null) {
        await suspension;
      } else if (!downloads.executionPermitted) {
        // This process-host permit lets accepted interactive work continue
        // after detach. Persistent UIDT/WorkManager hosts follow separately.
        await downloads.resumeAfterSystem(
          accountId: accountId,
          sessionEpoch: identity.epoch,
          authorizationGeneration: generation,
        );
      }
    });
    unawaited(_permit.catchError((Object _) {}));
  }

  void _downloadsChanged() {
    _activity.setDownloadsActive(
      downloads.executionPermitted && downloads.hasActiveDownloads,
    );
  }

  Future<void> close() => _closingOperation ??= _close();
  Future<void> _close() async {
    _closing = true;
    Object? failure;
    StackTrace? failureStack;
    Future<void> release(FutureOr<void> Function() action) async {
      try {
        await Future<void>.sync(action);
      } catch (error, stack) {
        failure ??= error;
        failureStack ??= stack;
      }
    }

    account.removeListener(_accountChanged);
    // Revoke immediately, before waiting for a grant already inside admission.
    // It must not start a new writer after native has entered STOPPING.
    final suspension = downloads.suspendForSystem();
    unawaited(suspension.catchError((Object _) {}));
    await release(server.close);
    await release(downloadHandler.close);
    await release(accountHandler.close);
    await release(endpoint.close);
    await _restoration?.catchError((Object _) {});
    await _permit.catchError((Object _) {});
    await release(() => suspension);
    // Checkpoint failure still drains the worker and releases its directory
    // lock in manager.close's finally block. Preserve that failure for native
    // FAILED ownership while releasing every resource we can confirm closed.
    await release(downloads.close);
    downloads.removeListener(_downloadsChanged);
    _activity.setDownloadsActive(false);
    await release(gateway.dispose);
    await release(account.dispose);
    await release(client.dispose);
    await release(database.close);
    await release(_activity.flush);
    if (failure != null) {
      Error.throwWithStackTrace(failure!, failureStack!);
    }
  }
}
