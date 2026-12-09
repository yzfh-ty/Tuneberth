import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart' as sqflite;
import 'package:tuneberth_android_owner/tuneberth_android_owner.dart';

import '../../features/library/data/cloud_audio_metadata_reader.dart';
import '../../features/library/domain/music_track.dart';
import '../../features/offline/data/offline_download_manager.dart';
import '../../features/offline/data/android_offline_storage_coordinator.dart';
import '../../features/offline/data/android_saf_offline_media_store.dart';
import '../../features/offline/data/offline_media_store.dart';
import '../../features/offline/domain/android_offline_storage.dart';
import '../../features/offline/data/offline_owner_endpoint.dart';
import '../../features/offline/data/offline_schedule_reconciler.dart';
import '../../features/offline/domain/offline_owner_protocol.dart';
import '../../features/offline/domain/offline_schedule_outbox.dart';
import '../auth/android_token_store.dart';
import '../auth/auth_session.dart';
import '../auth/token_store.dart';
import '../network/open115_client.dart';
import '../network/open115_gateway.dart';
import '../storage/app_preferences.dart';
import '../storage/music_database.dart';
import '../storage/music_database_restore.dart';
import 'owner_account.dart';
import 'owner_downloads.dart';
import 'owner_download_authority.dart';
import 'owner_gateway.dart';
import 'owner_native_scheduler.dart';
import 'owner_rpc.dart';
import 'owner_storage.dart';
import 'owner_runtime_activity.dart';
import 'owner_wire.dart';

part 'android_owner_maintenance.dart';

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
    if (context['v'] is! int ||
        context['v'] != 1 ||
        context.length != 5 ||
        context['systemScheduling'] != true) {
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
          await owner.detachConnection(id);
          return null;
        case 'drain':
          await owner.close();
          return null;
        case 'startHost':
          final arguments = OwnerWire.object(call.arguments);
          if (arguments.length != 3) throw const OwnerProtocolException();
          final raw = arguments['snapshot'];
          if (raw != null && raw is! String) {
            throw const OwnerProtocolException();
          }
          await owner.startSystemHost(
            hostId: OwnerWire.text(arguments, 'hostId'),
            mode: OwnerWire.text(arguments, 'mode'),
            snapshot: raw == null
                ? null
                : OfflineScheduleSnapshot.fromJson(jsonDecode(raw as String)),
          );
          return null;
        case 'stopHost':
          if (call.arguments is! String) throw const OwnerProtocolException();
          await owner.stopSystemHost(call.arguments as String);
          return null;
        default:
          throw const OwnerProtocolException();
      }
    });
    // Start under a confirmed execution reference while native still retains
    // its startup/pending-attach references. Drain also awaits this operation.
    if (!owner.requiresBackupRecovery) {
      owner.startRestoration();
      // Install before ready exposes the first mutating UI exchange. A process
      // death between manifest commit and native replace still has a durable
      // reconciliation wakeup, subject to the OS's scheduling constraints.
      await owner._installRepair();
      await owner._schedule(repair: true);
    }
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
    required this.storage,
    required this.mediaStores,
    required this.mediaMigration,
  });
  final String bootId;
  final AppPreferences preferences;
  final MusicDatabase database;
  final Open115Client client;
  final AuthSession account;
  final Open115Gateway gateway;
  final OfflineDownloadManager downloads;
  final OwnerDownloadAuthority authority;
  final AndroidOfflineStorageCoordinator storage;
  final OfflineMediaStoreRouter mediaStores;
  final AndroidOfflineMediaStoreCoordinator mediaMigration;
  late final OwnerStorageHandler storageHandler;
  BackupRestoreMaintenanceLease? _storageApplyLease;
  Future<AndroidOfflineStorageSnapshot>? _storageOperation;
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
  late final OwnerNativeScheduler _nativeScheduler;
  late final OfflineScheduleReconciler _scheduleReconciler;
  final _scheduleFlights = <Future<void>>{};
  Future<void> _hostTail = Future.value();
  final _hostStops = <String, Future<void>>{};
  _SystemHost? _host;
  int _interactiveAdmissions = 0;
  bool _requiresBackupRecovery = true;
  bool _downloadsInitializationStarted = false;
  bool _downloadsReady = false;
  int _downloadProjectionGeneration = 0;
  Future<bool>? _recoveryRefresh;
  Future<void>? _repairInstallation;
  final _acceptedOperations = <Future<void>>{};
  _MaintenanceAttempt? _maintenanceAttempt;
  bool _maintenanceNeedsDrain = false;
  int _nativeGateGeneration = 0;
  bool _shutdownRetired = false;
  BackupRestoreMaintenanceLease? _retiredMaintenanceLease;
  BackupRestoreMaintenanceLease? _lastReleasedMaintenanceLease;
  Future<Map<String, Object?>>? _releasedLeaseRetirement;
  final _storageVerifierStores = Set<OfflineMediaStore>.identity();

  /// Ordinary admission stays fenced until recovery/maintenance has confirmed
  /// the writer drain and native rearm. This grants no orphan takeover rights.
  bool get requiresBackupRecovery =>
      _requiresBackupRecovery ||
      _shutdownRetired ||
      storage.recoveryRequired ||
      _maintenanceAttempt != null ||
      _recoveryRefresh != null;

  Future<void> detachConnection(String id) => _detachMaintenanceConnection(id);

  static Future<AndroidOwnerRuntime> open({
    required String bootId,
    required Directory directory,
    AppPreferences? preferences,
    Open115Client? client,
    TokenStore? tokenStore,
    Future<OfflineMediaStore> Function(OfflineMediaStoreDescriptor)?
    createMediaStore,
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
    final offlineDirectory = Directory(p.join(directory.path, 'offline_audio'));
    final storageControlDirectory = Directory(
      p.join(directory.path, 'offline_control'),
    );
    late final AndroidOfflineStorageCoordinator storage;
    final mediaStores = OfflineMediaStoreRouter(
      createStore:
          createMediaStore ??
          (descriptor) async => AndroidSafOfflineMediaStore(
            descriptor: descriptor,
            effectiveNativeStore: () =>
                storage.effectiveNativeStore(descriptor.nativeStore!),
          ),
    );
    final mediaMigration = AndroidOfflineMediaStoreCoordinator(
      controlDirectory: storageControlDirectory,
    );
    late final AndroidOwnerRuntime runtime;
    storage = AndroidOfflineStorageCoordinator(
      bootId: bootId,
      controlDirectory: storageControlDirectory,
      verifyStore: (descriptor) async {
        if (descriptor == null) return;
        final health = await (await mediaStores.resolve(descriptor)).health();
        if (!health.available) {
          throw AndroidOfflineStorageException(health.message ?? '离线目录暂不可用');
        }
      },
      verifyGrantedStore: (native) =>
          runtime._verifyGrantedNativeStore(native, createMediaStore),
      migrate: (planId, target, commitActive) async {
        await mediaMigration.apply(
          manager: runtime.downloads,
          planId: planId,
          targetDescriptor: target,
          ownerDrained: runtime._storageApplyLease != null,
          commitActive: commitActive,
          commitCatalog: (before, after) async {
            await database.relocateOfflineMedia(
              before: before,
              after: after,
              maintenanceLease: runtime._storageApplyLease,
            );
          },
        );
      },
    );
    final downloads = OfflineDownloadManager(
      directory: offlineDirectory,
      mediaStores: mediaStores,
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
    runtime = AndroidOwnerRuntime._(
      bootId: bootId,
      preferences: preferences,
      database: database,
      client: client,
      account: account,
      gateway: gateway,
      downloads: downloads,
      authority: authority,
      storage: storage,
      mediaStores: mediaStores,
      mediaMigration: mediaMigration,
    );
    runtime._wire();
    try {
      await storage.initialize();
      await mediaStores.activate(storage.activeDescriptor);
      final maintenance = await database.getBackupRestoreMaintenance();
      if (!maintenance.blocked && storage.snapshot.configurationValid) {
        await runtime._setMaintenanceGate(blocked: true);
        runtime._downloadsInitializationStarted = true;
        await downloads.initialize();
        runtime._downloadsReady = true;
        try {
          await storage.recoverAtColdStartup();
        } catch (_) {
          // Keep this Owner available for device controls and exact recovery.
        }
        if (storage.recoveryRequired || downloads.mediaMigrationBlocked) {
          await runtime._activity.flush();
          return runtime;
        }
        await storage.refresh();
        await runtime._setMaintenanceGate(blocked: false);
        runtime._requiresBackupRecovery = false;
        runtime._downloadsChanged();
      }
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
    _nativeScheduler = OwnerNativeScheduler(
      userInitiated: () => _interactiveAdmissions > 0,
    );
    _scheduleReconciler = OfflineScheduleReconciler(
      store: downloads,
      scheduler: _nativeScheduler,
      readCurrentSchedule: downloads.readCurrentSchedule,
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
        // Device copies are readable before token/profile restoration. Build
        // generation and account from one observed authority, and retain the
        // last durable generation while unconfirmed changes revoke cloud use.
        final identity = authority.identity;
        final known =
            authority.accountScopeKnown &&
            identity.generation == _downloadProjectionGeneration;
        return OfflineOwnerIdentity(
          bootId: bootId,
          authorizationGeneration: _downloadProjectionGeneration,
          accountId: known ? identity.accountId : null,
          accountScopeKnown: known,
        );
      },
      catalogRevision: database.getCatalogRevision,
    );
    downloadHandler = OwnerDownloadsHandler(
      endpoint: endpoint,
      emit: (id, event) => server.emit(event, connectionId: id),
    );
    storageHandler = OwnerStorageHandler(
      coordinator: storage,
      applyMaintenance: _applyStorageMaintenance,
      reauthorizeMaintenance: _reauthorizeStorageMaintenance,
      emit: server.emit,
    );
    storage.addListener(_storageChanged);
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
    if (operation == 'maintenance.retire') {
      return _retireBackupMaintenance(payload, context);
    }
    if (_shutdownRetired && operation != 'maintenance.status') {
      return Future.error(const OwnerUnavailableException());
    }
    if (operation == 'maintenance.acquire') {
      return _acquireBackupMaintenance(
        payload,
        context,
      ).then((lease) => lease.toJson());
    }
    if (operation == 'maintenance.release') {
      return _releaseBackupMaintenance(payload, context);
    }
    if (operation == 'maintenance.status' ||
        operation == 'maintenance.refresh') {
      if (payload.isNotEmpty) {
        return Future.error(const OwnerProtocolException());
      }
      return _activity.run(() async {
        if (_closing) throw const OwnerUnavailableException();
        if (operation == 'maintenance.refresh') {
          await refreshBackupRecovery();
        }
        return _backupRecoveryStatus();
      });
    }
    // Device controls remain available while account restoration or persistent
    // maintenance fences ordinary cloud/download admission. Apply verifies its
    // held capability separately; plan/cancel use the coordinator's own fence.
    if (storageHandler.accepts(operation)) {
      return _runAccepted(
        () => storageHandler.handle(operation, payload, context),
      );
    }
    if (requiresBackupRecovery &&
        !const {
          'account.snapshot',
          'account.disconnect',
          'account.cancelAuthorizing',
        }.contains(operation)) {
      return Future.error(const OwnerUnavailableException());
    }
    for (final handler in <OwnerRpcHandler>[
      accountHandler,
      gatewayHandler,
      downloadHandler,
    ]) {
      if (handler.accepts(operation)) {
        final admittedPermit = _permit;
        return _runAccepted(() async {
          if (_closing) throw const OwnerUnavailableException();
          final interactive =
              operation == 'downloads.execute' &&
              const {
                'enqueue',
                'enqueueBatch',
                'resume',
                'retry',
              }.contains(payload['operation']);
          if (interactive) _interactiveAdmissions++;
          try {
            if (operation == 'downloads.execute') {
              // Account restoration can notify a confirmed identity while an
              // earlier revocation is still checkpointing. Admit only after
              // that real drain; the endpoint then checks current authority.
              await admittedPermit;
            }
            final result = await handler.handle(operation, payload, context);
            if (interactive) {
              // A durable mutation keeps its receipt even if OS registration
              // fails. The outbox and preinstalled repair job retain delivery.
              // Reinstall even if already ACKed. An explicit visible command
              // is also the only action allowed to clear Android's user-stop
              // fence; a duplicate admission must not disappear into idle.
              await _schedule(repair: true).catchError((Object _) {});
            }
            return result;
          } finally {
            if (interactive) _interactiveAdmissions--;
          }
        });
      }
    }
    return Future.error(const OwnerProtocolException());
  }

  Future<Map<String, Object?>> _backupRecoveryStatus() async {
    final state = await database.getBackupRestoreMaintenance();
    return {
      'recoveryRequired': requiresBackupRecovery,
      'persistentBlocked': state.blocked,
    };
  }

  void _storageChanged() {
    if (_closing) return;
    server.emit(const OwnerRpcEvent('storage', {}));
  }

  Future<void> _drainStorageVerifiers() async {
    Object? failure;
    StackTrace? failureStack;
    for (final store in _storageVerifierStores.toList()) {
      try {
        await store.close();
        _storageVerifierStores.remove(store);
      } catch (error, stack) {
        failure ??= error;
        failureStack ??= stack;
      }
    }
    if (failure != null) Error.throwWithStackTrace(failure, failureStack!);
  }

  Future<void> _verifyGrantedNativeStore(
    OfflineNativeStore native,
    Future<OfflineMediaStore> Function(OfflineMediaStoreDescriptor)? factory,
  ) async {
    await _drainStorageVerifiers();
    if (_closing || _shutdownRetired) throw const OwnerUnavailableException();
    final descriptor = OfflineMediaStoreDescriptor(
      kind: OfflineMediaStoreKind.androidSaf,
      storeId: native.storeId,
      storageGeneration: 1,
      nativeStore: native,
    );
    final store = factory == null
        ? AndroidSafOfflineMediaStore(descriptor: descriptor)
        : await factory(descriptor);
    _storageVerifierStores.add(store);
    try {
      if (store.descriptor != descriptor) throw const OwnerProtocolException();
      final health = await store.health();
      if (!health.available) {
        throw const AndroidOfflineStorageException('所选目录授权暂不可用');
      }
    } finally {
      await store.close();
      _storageVerifierStores.remove(store);
    }
  }

  Future<AndroidOfflineStorageSnapshot> _applyStorageMaintenance(
    AndroidOfflineStoragePlan plan,
    int expectedRevision,
    int expectedGeneration,
    BackupRestoreMaintenanceLease lease,
    OwnerCallContext context,
  ) {
    if (_storageOperation != null) {
      return Future.error(const OwnerUnavailableException());
    }
    final completion = Completer<AndroidOfflineStorageSnapshot>();
    _storageOperation = completion.future;
    unawaited(() async {
      try {
        final attempt = _maintenanceAttempt;
        final state = await database.getBackupRestoreMaintenance();
        if (_closing ||
            context.isCancelled() ||
            !_downloadsReady ||
            attempt == null ||
            attempt.lease != lease ||
            attempt.released ||
            attempt.release != null ||
            state.activeLease != lease ||
            lease.bootId != bootId ||
            lease.connectionId != context.connectionId ||
            storage.pendingPlan?.id != plan.id) {
          throw const OwnerUnavailableException();
        }
        await _setMaintenanceGate(blocked: true);
        _storageApplyLease = lease;
        completion.complete(
          await storage.apply(
            expectedRevision: expectedRevision,
            expectedGeneration: expectedGeneration,
            planId: plan.id,
          ),
        );
      } catch (error, stack) {
        completion.completeError(error, stack);
      } finally {
        _storageApplyLease = null;
        _storageOperation = null;
      }
    }());
    return completion.future;
  }

  Future<AndroidOfflineStorageSnapshot> _reauthorizeStorageMaintenance(
    AndroidOfflineStoragePlan plan,
    int expectedRevision,
    int expectedGeneration,
    List<OfflineNativeStore> renewedStores,
    BackupRestoreMaintenanceLease lease,
    OwnerCallContext context,
  ) {
    if (_storageOperation != null || _shutdownRetired) {
      return Future.error(const OwnerUnavailableException());
    }
    final completion = Completer<AndroidOfflineStorageSnapshot>();
    _storageOperation = completion.future;
    unawaited(() async {
      try {
        final state = await database.getBackupRestoreMaintenance();
        final attempt = _maintenanceAttempt;
        if (_closing ||
            context.isCancelled() ||
            attempt?.lease != lease ||
            attempt!.released ||
            attempt.release != null ||
            state.activeLease != lease ||
            lease.bootId != bootId ||
            lease.connectionId != context.connectionId ||
            storage.pendingPlan?.id != plan.id) {
          throw const OwnerUnavailableException();
        }
        await _setMaintenanceGate(blocked: true);
        completion.complete(
          await storage.reauthorize(
            expectedRevision: expectedRevision,
            expectedGeneration: expectedGeneration,
            planId: plan.id,
            renewedStores: renewedStores,
          ),
        );
      } catch (error, stack) {
        completion.completeError(error, stack);
      } finally {
        _storageOperation = null;
      }
    }());
    return completion.future;
  }

  Future<void> _installRepair() {
    final existing = _repairInstallation;
    if (existing != null) return existing;
    final operation = _nativeScheduler.installRepair();
    _repairInstallation = operation;
    unawaited(
      operation.then<void>(
        (_) {},
        onError: (Object _) {
          // Registration is idempotent. A later explicit recovery may retry a
          // transient platform failure without recreating the download manager.
          if (identical(_repairInstallation, operation)) {
            _repairInstallation = null;
          }
        },
      ),
    );
    return operation;
  }

  /// Explicitly opens a previously cold graph only after the durable fence is
  /// gone. Concurrent calls share initialization; a failed manager retains its
  /// own failed initialize Future and cannot silently acquire a second writer.
  Future<bool> refreshBackupRecovery() {
    if (_closing || _shutdownRetired) {
      return Future.error(const OwnerUnavailableException());
    }
    final existing = _recoveryRefresh;
    if (existing != null) return existing;
    final completion = Completer<bool>();
    final operation = completion.future;
    _recoveryRefresh = operation;
    unawaited(() async {
      try {
        final ready = await _activity.run(() async {
          if (_closing) return false;
          final maintenance = await database.getBackupRestoreMaintenance();
          if (_closing || maintenance.blocked || _maintenanceAttempt != null) {
            return false;
          }
          if (!_requiresBackupRecovery) return true;
          await _setMaintenanceGate(blocked: true);
          await storage.refresh();
          if (!storage.snapshot.configurationValid) return false;
          await mediaStores.activate(storage.activeDescriptor);
          if (_closing || _maintenanceAttempt != null) return false;
          _downloadsInitializationStarted = true;
          await downloads.initialize();
          _downloadsReady = true;
          if (storage.recoveryRequired) {
            await storage.recoverAtColdStartup();
          }
          if (storage.recoveryRequired || downloads.mediaMigrationBlocked) {
            return false;
          }
          if (_closing || _maintenanceAttempt != null) return false;
          if (_maintenanceNeedsDrain) {
            // An explicit refresh after a failed, detached acquisition must
            // drain the old permit, then obtain fresh manager/host confirmation.
            _permit = _permit.catchError((Object _) {});
            await _drainMaintenanceWriters(waitForRefresh: false);
          }
          if (_closing || _maintenanceAttempt != null) return false;
          await _installRepair();
          if (_closing || _maintenanceAttempt != null) return false;
          // Keep ordinary RPC/host admission closed through registration. No
          // pending/current schedule read may implicitly initialize cold state.
          await _schedule(repair: true, recovering: true);
          if (_closing || _maintenanceAttempt != null) return false;
          final snapshot = await downloads.readCurrentSchedule();
          if (_closing || _maintenanceAttempt != null) return false;
          await _nativeScheduler.rearm(snapshot);
          if (_closing || _maintenanceAttempt != null) return false;
          // The native pump may deliver a host as soon as its open ACK is sent.
          // Let that confirmed host run; _recoveryRefresh still fences ordinary
          // RPC admission until the ACK has actually reached this isolate.
          _requiresBackupRecovery = false;
          try {
            await _setMaintenanceGate(blocked: false);
          } catch (_) {
            try {
              await _withdrawUnconfirmedOpen();
            } catch (_) {}
            rethrow;
          }
          if (_closing || _maintenanceAttempt != null) return false;
          _maintenanceNeedsDrain = false;
          _downloadsChanged();
          startRestoration();
          return true;
        });
        completion.complete(ready);
      } catch (error, stack) {
        completion.completeError(error, stack);
      } finally {
        if (identical(_recoveryRefresh, operation)) _recoveryRefresh = null;
      }
    }());
    return operation;
  }

  void startRestoration() {
    if (_closing ||
        _shutdownRetired ||
        _requiresBackupRecovery ||
        storage.recoveryRequired ||
        _restoration != null) {
      return;
    }
    _restoration = _activity.run(() async {
      if (!_closing && !_requiresBackupRecovery && !storage.recoveryRequired) {
        await account.restore();
      }
    });
    unawaited(_restoration!.catchError((Object _) {}));
  }

  void _accountChanged() {
    if (_closing || _shutdownRetired) return;
    if (authority.observe(account)) {
      if (_downloadsReady) downloads.cancelForSessionChange();
    }
    final generation = authority.identity.generation;
    if (generation != null && generation > _downloadProjectionGeneration) {
      _downloadProjectionGeneration = generation;
    }
    endpoint.authorityChanged();
    if (_requiresBackupRecovery || storage.recoveryRequired) return;
    final identity = authority.identity;
    // A suspension revokes synchronously; the queued tail only awaits its
    // actual drain. Transient restoring of the same authority keeps its permit.
    final suspension = identity.accountId == null || identity.generation == null
        ? downloads.suspendForSystem()
        : null;
    unawaited(suspension?.catchError((Object _) {}));
    // Account authority can revoke a lease; restoring credentials cannot create
    // one. Only a fresh, confirmed Android execution host may permit transfers.
    if (suspension == null) {
      if (_host == null) {
        unawaited(_schedule(repair: true).catchError((Object _) {}));
      }
      return;
    }
    final previous = _permit;
    _permit = _activity.run(() async {
      await previous.catchError((Object _) {});
      await suspension;
    });
    unawaited(_permit.catchError((Object _) {}));
  }

  void _downloadsChanged() {
    _activity.setDownloadsActive(
      downloads.executionPermitted && downloads.hasActiveDownloads,
    );
    if (_closing ||
        _shutdownRetired ||
        _requiresBackupRecovery ||
        storage.recoveryRequired) {
      return;
    }
    unawaited(_schedule().catchError((Object _) {}));
    final host = _host;
    if (host != null &&
        !host.starting &&
        !downloads.hasPendingCatalogPublication &&
        !host.targets.any(downloads.acceptsScheduledTarget)) {
      unawaited(_finishSystemHost(host).catchError((Object _) {}));
    }
  }

  Future<void> _schedule({bool repair = false, bool recovering = false}) {
    if (_closing ||
        _shutdownRetired ||
        !_downloadsReady ||
        storage.recoveryRequired ||
        downloads.mediaMigrationBlocked ||
        (_requiresBackupRecovery && !recovering)) {
      return Future.value();
    }
    late final Future<void> operation;
    // Hold native ownership before reading or delivering. The reconciler
    // coalesces concurrent callers while retaining every commit wakeup.
    operation = _activity
        .run(() {
          if (_closing ||
              _shutdownRetired ||
              storage.recoveryRequired ||
              downloads.mediaMigrationBlocked ||
              (_requiresBackupRecovery && !recovering)) {
            return Future<void>.value();
          }
          return repair
              ? _scheduleReconciler.repair()
              : _scheduleReconciler.invalidate();
        })
        .whenComplete(() {
          _scheduleFlights.remove(operation);
        });
    _scheduleFlights.add(operation);
    return operation;
  }

  Future<void> _queueHost(Future<void> Function() work) {
    final operation = _hostTail
        .catchError((Object _) {})
        .then((_) => _activity.run(work));
    _hostTail = operation;
    return operation;
  }

  /// Native retains this exact JobService reference before calling Dart. The
  /// entire committed snapshot must still match; a stale host cannot borrow a
  /// newer admission, even from the same account and stable content ID.
  Future<void> startSystemHost({
    required String hostId,
    required String mode,
    OfflineScheduleSnapshot? snapshot,
  }) {
    if (_closing ||
        hostId.isEmpty ||
        hostId.length > 128 ||
        !const {'uidt', 'network', 'repair'}.contains(mode) ||
        (mode == 'repair') != (snapshot == null)) {
      return Future.error(const OwnerProtocolException());
    }
    if (_shutdownRetired ||
        _requiresBackupRecovery ||
        storage.recoveryRequired ||
        downloads.mediaMigrationBlocked) {
      // A stale OS job is ordinary while recovery is pending. Finish its native
      // reference without touching the manager, schedule store or credentials.
      final operation = _queueHost(() => _nativeScheduler.finish(hostId));
      _trackHostStop(hostId, operation);
      return operation;
    }
    final host = _SystemHost(hostId, snapshot?.targets ?? const []);
    _host = host;
    // Revoke synchronously before waiting for a predecessor or restoration.
    final suspension = downloads.suspendForSystem();
    return _queueHost(() async {
      await suspension;
      if (_closing || !identical(_host, host)) return;
      if (mode == 'repair') {
        await _schedule(repair: true);
      } else {
        startRestoration();
        await _restoration?.catchError((Object _) {});
        if (_closing || !identical(_host, host)) return;
        final current = await downloads.readCurrentSchedule();
        final identity = authority.identity;
        if (snapshot!.revision == current.revision &&
            snapshot.hasSameTargets(current) &&
            snapshot.targets.isNotEmpty &&
            snapshot.targets.every(downloads.acceptsScheduledTarget) &&
            identity.accountId != null &&
            identity.generation != null &&
            snapshot.targets.every(
              (target) =>
                  target.accountId == identity.accountId &&
                  target.authorizationGeneration == identity.generation,
            )) {
          // There is no await between lease validation and entering manager's
          // permit gate. A concurrent stop synchronously advances its fence.
          if (!identical(_host, host) || _closing) return;
          try {
            await downloads.resumeAfterSystem(
              accountId: identity.accountId!,
              sessionEpoch: identity.epoch,
              authorizationGeneration: identity.generation!,
              permittedTargets: snapshot.targets,
            );
          } on StateError {
            if (_closing || !identical(_host, host)) return;
            if (identity == authority.identity) rethrow;
            // A real authority change is an ordinary lease revocation, not a
            // corrupt engine. The manager has already fenced that generation.
          }
        } else {
          await _schedule(repair: true);
        }
      }
      if (!identical(_host, host) || _closing) return;
      host.starting = false;
      if (mode == 'repair' ||
          !downloads.executionPermitted ||
          (!downloads.hasPendingCatalogPublication &&
              !host.targets.any(downloads.acceptsScheduledTarget))) {
        // Queue after this start operation, rather than awaiting our own tail.
        unawaited(_finishSystemHost(host).catchError((Object _) {}));
      }
    });
  }

  Future<void> stopSystemHost(String hostId) {
    final host = _host;
    if (host == null || host.id != hostId) {
      return _hostStops[hostId] ?? Future.value();
    }
    _host = null;
    final suspension = downloads.suspendForSystem();
    final operation = _queueHost(() async {
      await suspension;
      await _schedule();
    });
    _trackHostStop(hostId, operation);
    return operation;
  }

  Future<void> _finishSystemHost(_SystemHost host) {
    if (!identical(_host, host)) return Future.value();
    _host = null;
    final suspension = downloads.suspendForSystem();
    final operation = _queueHost(() async {
      await suspension;
      await _schedule();
      await _nativeScheduler.finish(host.id);
    });
    _trackHostStop(host.id, operation);
    return operation;
  }

  void _trackHostStop(String id, Future<void> operation) {
    _hostStops[id] = operation;
    unawaited(
      operation.then<void>(
        (_) {
          if (identical(_hostStops[id], operation)) _hostStops.remove(id);
        },
        onError: (Object _) {
          // Retain a failed drain: a late stop cannot turn uncertainty into ACK.
        },
      ),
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
    final suspension = _downloadsInitializationStarted
        ? downloads.suspendForSystem()
        : Future<void>.value();
    unawaited(suspension.catchError((Object _) {}));
    await release(server.close);
    await release(downloadHandler.close);
    await release(storageHandler.close);
    await release(accountHandler.close);
    await release(endpoint.close);
    await release(() async {
      await _recoveryRefresh;
    });
    await release(_closeMaintenance);
    await release(storage.close);
    await release(_drainStorageVerifiers);
    storage.removeListener(_storageChanged);
    await _restoration?.catchError((Object _) {});
    await _permit.catchError((Object _) {});
    await _hostTail.catchError((Object _) {});
    await release(() => suspension);
    await release(() async {
      await Future.wait(_scheduleFlights.toList());
      // Flush cancellation/completion changes before releasing the store.
      if (_downloadsReady && !requiresBackupRecovery) {
        await _scheduleReconciler.reconcile();
      }
    });
    await release(_scheduleReconciler.close);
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

final class _SystemHost {
  _SystemHost(this.id, this.targets);
  final String id;
  final List<OfflineScheduleTarget> targets;
  bool starting = true;
}
