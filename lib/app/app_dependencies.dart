import 'dart:async';
import 'dart:io';

import '../core/backup/backup_restore_service.dart';
import '../core/backup/backup_archive.dart';
import '../core/lifecycle/runtime_graph_lifecycle.dart';
import '../core/storage/music_database_restore.dart';

import 'package:flutter/foundation.dart';
import 'package:media_kit/media_kit.dart';
import 'package:path/path.dart' as p;

import '../core/auth/auth_session.dart';
import '../core/backup/backup_export_service.dart';
import '../core/auth/cloud115_account.dart';
import '../core/auth/token_store.dart';
import '../core/auth/desktop_token_store.dart';
import '../core/network/open115_client.dart';
import '../core/network/open115_config.dart';
import '../core/network/open115_gateway.dart';
import '../core/network/cloud115_gateway.dart';
import '../core/storage/app_preferences.dart';
import '../core/storage/music_database.dart';
import '../features/library/data/cloud_audio_metadata_reader.dart';
import '../features/library/data/local_library_scanner.dart';
import '../features/library/data/android_saf_library.dart';
import '../features/library/data/android_audio_open.dart';
import '../features/library/data/local_metadata_reader.dart';
import '../features/library/data/local_media_content_verifier.dart';
import '../features/library/data/android_saf_media_content_verifier.dart';
import '../features/library/data/cloud_media_content_verifier.dart';
import '../features/library/data/media_relink_content_verifier.dart';
import '../features/library/data/media_relink_service.dart';
import '../features/library/data/tuneberth_library_repository.dart';
import '../features/library/domain/local_folder_relocation.dart';
import '../features/library/domain/music_track.dart';
import '../features/library/presentation/audio_file_open_controller.dart';
import '../features/library/presentation/library_controller.dart';
import '../features/offline/data/offline_download_manager.dart';
import '../features/offline/data/offline_directory_coordinator.dart';
import '../features/offline/domain/offline_downloads.dart';
import '../features/offline/presentation/offline_directory_controller.dart';
import '../features/playback/data/audio_focus_playback_engine.dart';
import '../features/playback/data/audio_session_focus.dart';
import '../features/playback/data/composite_audio_settings.dart';
import '../features/playback/data/crossfade_playback_engine.dart';
import '../features/playback/data/media_kit_playback_engine.dart';
import '../features/playback/data/mpv_equalizer_backend.dart';
import '../features/playback/data/mpv_replay_gain_backend.dart';
import '../features/playback/data/playback_http_source_bridge.dart';
import '../features/playback/data/saf_playback_engine.dart';
import '../features/playback/domain/crossfade_control.dart';
import '../features/playback/domain/playback_engine.dart';
import '../features/playback/domain/playback_session_snapshot.dart';
import '../features/playback/domain/equalizer_settings.dart';
import '../features/playback/domain/replay_gain_settings.dart';
import '../features/playback/domain/system_media_session.dart';
import '../features/playback/presentation/crossfade_controller.dart';
import '../features/playback/presentation/equalizer_controller.dart';
import '../features/playback/presentation/replay_gain_controller.dart';
import '../features/playback/presentation/playback_coordinator.dart';
import 'android_ui_owner.dart';
import 'app_account_commands.dart';
import 'app_download_commands.dart';
import 'app_gateway_commands.dart';
import 'app_process_services.dart';
import 'app_graph_cleanup.dart';
import 'app_graph_environment.dart';
import 'prepared_app_graph.dart';
import 'offline_catalog_publication.dart';

/// Holds wired application services and manages graceful resource disposal.
class AppDependencies {
  AppDependencies({
    required AppPreferences? preferences,
    required this.database,
    this._open115Client,
    required Cloud115Account authSession,
    required Cloud115Gateway open115Gateway,
    required this.libraryRepository,
    required this.libraryController,
    required this.playbackEngine,
    required this.playbackCoordinator,
    this.safLibrary,
    OfflineDownloads? offlineDownloads,
    Future<void> Function(String value)? saveAccountAppId,
    this._ensureOwnerMaintenance,
    this._offlineCatalogPublication,
    Future<void> Function()? closeOfflineDownloads,
    void Function()? onOfflineSessionChanged,
    this.offlineDirectory,
    this.equalizer,
    this.replayGain,
    this.crossfade,
    this.invalidateCloudPlaybackSources,
    this.closePlaybackSettings,
    this.closeOwnerConnection,
    void Function()? disposeAuthSession,
    void Function()? disposeCloudGateway,
    AudioFilesPicker? audioFilesPicker,
    AndroidAudioOpenConnection? audioFilesAndroidOpen,
    MediaRelinkContentVerifier? mediaContentVerifier,
    RuntimeGraphLifecycle? lifecycle,
  }) : _preferencesWriter = preferences,
       _rawAuthSession = authSession,
       _rawDownloads = offlineDownloads,
       _lifecycle = lifecycle ?? RuntimeGraphLifecycle.active(),
       _disposeAuthSession =
           disposeAuthSession ??
           (authSession is AuthSession ? authSession.dispose : null),
       _disposeCloudGateway =
           disposeCloudGateway ??
           (open115Gateway is Open115Gateway ? open115Gateway.dispose : null),
       _closeOfflineDownloads =
           closeOfflineDownloads ??
           (offlineDownloads is OfflineDownloadManager
               ? offlineDownloads.close
               : null),
       _onOfflineSessionChanged =
           onOfflineSessionChanged ??
           (offlineDownloads is OfflineDownloadManager
               ? offlineDownloads.cancelForSessionChange
               : null) {
    this.preferences = preferences?.withWriteAdmission(
      _requireInteractiveActive,
    );
    _accountCommands = AppAccountCommands(
      account: authSession,
      saveAppId: saveAccountAppId,
    );
    this.authSession = _accountCommands;
    _gatewayCommands = AppGatewayCommands(gateway: open115Gateway);
    this.open115Gateway = _gatewayCommands;
    this.mediaContentVerifier =
        mediaContentVerifier ??
        MediaRelinkContentVerifier(
          local: LocalMediaContentVerifier(),
          saf: safLibrary == null
              ? null
              : AndroidSafMediaContentVerifier(library: safLibrary!),
          cloud: CloudMediaContentVerifier(gateway: _gatewayCommands),
          requireAdmission: _requireInteractiveActive,
        );
    mediaRelinkService = database == null
        ? null
        : MediaRelinkService(
            database: database!,
            verifier: this.mediaContentVerifier,
          );
    if (mediaRelinkService case final service?) {
      libraryController.installMediaRelinkService(service);
    }
    _downloadCommands = offlineDownloads == null
        ? null
        : AppDownloadCommands(
            downloads: offlineDownloads,
            sourceTrack: (selected) =>
                libraryController.sourceTrackForId(selected.id),
          );
    if (saveAccountAppId != null) {
      preferences?.delegateOpen115AppIdWrites(_accountCommands.saveAppId);
    }
    audioFiles = AudioFileOpenController(
      library: libraryController,
      playback: playbackCoordinator,
      safLibrary: safLibrary,
      picker: audioFilesPicker,
      androidOpen: audioFilesAndroidOpen,
      allowPlatformAudioOpen: _lifecycle.isActive,
      lifecycle: _lifecycle,
    );
    libraryController.addListener(_refreshPlaybackMetadata);
    _authSessionEpoch = authSession.sessionEpoch;
    authSession.addListener(_onAuthSessionChanged);
  }

  late final AppPreferences? preferences;
  final AppPreferences? _preferencesWriter;
  final RuntimeGraphLifecycle _lifecycle;
  final MusicDatabase? database;
  final Open115Client? _open115Client;
  late final Cloud115Account authSession;
  late final Cloud115Gateway open115Gateway;
  final Cloud115Account _rawAuthSession;
  late final AppAccountCommands _accountCommands;
  late final AppGatewayCommands _gatewayCommands;
  final void Function()? _disposeAuthSession;
  final void Function()? _disposeCloudGateway;
  final TuneberthLibraryRepository? libraryRepository;
  final LibraryController libraryController;
  final PlaybackEngine playbackEngine;
  final PlaybackCoordinator playbackCoordinator;
  late final AudioFileOpenController audioFiles;
  late final MediaRelinkContentVerifier mediaContentVerifier;
  late final MediaRelinkService? mediaRelinkService;
  final AndroidSafLibrary? safLibrary;
  OfflineDownloads? get offlineDownloads => _downloadCommands;
  OfflineDownloads? _rawDownloads;
  late AppDownloadCommands? _downloadCommands;
  final Future<void> Function()? _ensureOwnerMaintenance;
  final OfflineCatalogPublication? _offlineCatalogPublication;
  // Composition owns lifecycle. UI/facade consumers cannot close a shared
  // download owner or convert a connection detach into a user cancellation.
  final Future<void> Function()? _closeOfflineDownloads;
  final void Function()? _onOfflineSessionChanged;
  final OfflineDirectoryController? offlineDirectory;
  final EqualizerController? equalizer;
  final ReplayGainController? replayGain;
  final CrossfadeController? crossfade;
  final Future<void> Function()? invalidateCloudPlaybackSources;

  /// Released only after every native player has successfully disposed.
  final Future<void> Function()? closePlaybackSettings;

  /// Shared Android UI lease. Release after all RPC consumers have drained.
  final Future<void> Function()? closeOwnerConnection;
  int _playbackLibraryRevision = -1;
  late int _authSessionEpoch;
  Future<void>? _disposal;
  AppGraphResidence? _processResidence;
  bool _resourcesReleased = false;
  bool _interactiveRetirementStarted = false;
  Future<void>? _interactiveRetirementDrain;
  Future<void>? _restoreRetirement;
  bool _restoreRetirementStarted = false;
  bool _downloadsSuspended = false;
  bool _downloadsDrained = false;
  bool _downloadsCloseStarted = false;
  bool _downloadsClosed = false;
  bool _externalProducersDrained = false;
  bool _maintenanceConnected = false;
  final _releasedResources = <String>{};

  void _installDownloadsForActivation(OfflineDownloads downloads) {
    if (_lifecycle.phase != RuntimeGraphPhase.activating ||
        _disposal != null ||
        (_rawDownloads != null && !identical(_rawDownloads, downloads))) {
      throw StateError('候选播放器不能安装离线下载');
    }
    if (_rawDownloads != null) return;
    _rawDownloads = downloads;
    _downloadCommands = AppDownloadCommands(downloads: downloads);
    playbackCoordinator.installOfflineDownloadsForActivation(downloads);
  }

  void _startRestoredGraphBackgroundWork() {
    final manager = _rawDownloads;
    if (manager is OfflineDownloadManager) {
      unawaited(
        manager.resumeForegroundExecution().catchError((Object _) {
          debugPrint('离线执行许可未能恢复，可在下载页面重试');
        }),
      );
    }
    if (authSession.isConnected) {
      unawaited(
        libraryController.enrichCloudMetadata().catchError((Object _) {
          debugPrint('云端音乐信息未能刷新，可在曲库中重试');
        }),
      );
    }
    if (_rawAuthSession is! AuthSession) return;
    unawaited(() async {
      try {
        await authSession.restore();
        final manager = _rawDownloads;
        if (_lifecycle.isActive && manager is OfflineDownloadManager) {
          await manager.resumeForegroundExecution();
        }
      } catch (_) {
        debugPrint('115 登录或离线执行状态未能恢复，可在设置中重试');
      }
    }());
  }

  void _beginExternalRetirement() {
    mediaContentVerifier.beginRetirement();
    _accountCommands.beginRetirement();
    _gatewayCommands.beginRetirement();
    _downloadCommands?.beginRetirement();
    offlineDirectory?.beginRetirement();
  }

  /// Retire the whole old graph before a restore host acquires DB maintenance.
  /// Android's process-owned connection is attached before the UI detaches;
  /// remote writer quiescence still requires its exact maintenance acquire.
  /// Failure retains this graph and each confirmed stage for an explicit retry.
  Future<void> retireForRestore() {
    final existing = _restoreRetirement;
    if (existing != null) return existing;
    if ((_disposal != null || _resourcesReleased) &&
        !_restoreRetirementStarted) {
      return Future.error(StateError('播放器已开始普通关闭，不能再确认恢复退休'));
    }
    final completion = Completer<void>();
    _restoreRetirement = completion.future;
    completion.future.ignore();
    _restoreRetirementStarted = true;
    // Every public producer is fenced before native/notification callbacks.
    _beginExternalRetirement();
    unawaited(() async {
      try {
        beginInteractiveRetirement();
        if (!_maintenanceConnected) {
          await _ensureOwnerMaintenance?.call();
          _maintenanceConnected = true;
        }
        if (!_externalProducersDrained) {
          await Future.wait([
            drainInteractiveForRetirement(),
            _accountCommands.drainAccepted(),
            _gatewayCommands.drainAccepted(),
            if (_downloadCommands != null) _downloadCommands!.drainAccepted(),
            if (offlineDirectory != null)
              offlineDirectory!.drainForRetirement(),
          ]);
          final manager = _rawDownloads;
          if (manager is OfflineDownloadManager) {
            if (!_downloadsCloseStarted) {
              if (!_downloadsSuspended) {
                await manager.suspendForSystem();
                _downloadsSuspended = true;
              }
              if (!_downloadsDrained) {
                await manager.drainForMaintenance();
                _downloadsDrained = true;
              }
            }
            // close is sticky, including uncertainty. Never call suspend on a
            // closed manager or replace it after losing its close ACK.
            _downloadsCloseStarted = true;
            if (!_downloadsClosed) {
              await manager.close();
              _downloadsClosed = true;
            }
          } else if (_closeOfflineDownloads != null && !_downloadsClosed) {
            await _closeOfflineDownloads();
            _downloadsClosed = true;
          }
          await _offlineCatalogPublication?.sealAndDrain();
          final account = _rawAuthSession;
          if (account is AuthSession) await account.drainForRetirement();
          await _preferencesWriter?.drainAcceptedWrites();
          _externalProducersDrained = true;
        }
        await _startDisposal(strict: true);
        completion.complete();
      } catch (error, stack) {
        if (identical(_restoreRetirement, completion.future)) {
          _restoreRetirement = null;
        }
        completion.completeError(error, stack);
      }
    }());
    return completion.future;
  }

  void _requireInteractiveActive() {
    _lifecycle.requireActive();
    if (_interactiveRetirementStarted || _disposal != null) {
      throw StateError('播放器交互操作正在关闭');
    }
  }

  /// Synchronously fence interactive controls and their automatic successors.
  /// This is a player-work boundary, not yet an account/download maintenance
  /// capability: the host must separately drain those external producers before
  /// installing the durable database fence.
  void beginInteractiveRetirement() {
    if (_interactiveRetirementStarted) return;
    _requireInteractiveActive();
    _interactiveRetirementStarted = true;
    _lifecycle.retire();
    mediaContentVerifier.beginRetirement();
    // Close every plain admission flag before library/native callbacks can
    // synchronously reenter another exposed settings controller.
    crossfade?.beginRetirement();
    equalizer?.beginRetirement();
    replayGain?.beginRetirement();
    audioFiles.beginRetirement();
    libraryController.beginRetirement();
    playbackCoordinator.beginRetirement();
  }

  Future<void> drainInteractiveForRetirement() {
    beginInteractiveRetirement();
    final existing = _interactiveRetirementDrain;
    if (existing != null) return existing;
    final completion = Completer<void>();
    _interactiveRetirementDrain = completion.future;
    unawaited(() async {
      try {
        await Future.wait([
          mediaRelinkService?.close() ?? Future<void>.value(),
          mediaContentVerifier.close(),
          audioFiles.drainForRetirement(),
          libraryController.drainForRetirement(),
          playbackCoordinator.drainForRetirement(),
          if (crossfade != null) crossfade!.drainForRetirement(),
          if (equalizer != null) equalizer!.drainForRetirement(),
          if (replayGain != null) replayGain!.drainForRetirement(),
        ]);
        await _preferencesWriter?.drainAcceptedWrites();
        completion.complete();
      } catch (error, stack) {
        // Keep the same failed retirement. Native/writer uncertainty is not
        // permission to reactivate this graph or begin a database merge.
        completion.completeError(error, stack);
      }
    }());
    return completion.future;
  }

  /// Native players, readers, settings and graph stores are confirmed closed.
  /// An optional media-lease clear may still need the process owner's retry.
  bool get hasReleasedGraphResources => _resourcesReleased;

  bool get canExportBackup => database != null && _preferencesWriter != null;

  /// Captures committed user data while retaining this graph's stores. Saving
  /// the resulting immutable bytes does not hold up playback or retirement.
  Future<Uint8List> captureBackupArchive() {
    _requireInteractiveActive();
    final store = database;
    final preferences = _preferencesWriter;
    if (store == null || preferences == null) {
      return Future.error(StateError('当前音乐库不支持备份'));
    }
    return libraryController.withAcceptedContinuation((_) async {
      await playbackCoordinator.flushSession(requireConfirmation: true);
      final archive = await BackupExportService(
        database: store,
        preferences: preferences,
      ).capture();
      return const BackupArchiveCodec().encode(archive);
    });
  }

  void _onAuthSessionChanged() {
    if (!_lifecycle.isActive) return;
    if (_authSessionEpoch == authSession.sessionEpoch) return;
    _authSessionEpoch = authSession.sessionEpoch;
    _onOfflineSessionChanged?.call();
    playbackCoordinator.invalidateCloudSuccessor();
    final invalidateSources = invalidateCloudPlaybackSources;
    if (invalidateSources != null) {
      unawaited(
        Future<void>.sync(invalidateSources).catchError((Object _) {
          debugPrint('云端传输收尾失败，旧账号来源已撤销');
        }),
      );
    }
  }

  void _refreshPlaybackMetadata() {
    if (!_lifecycle.isActive) return;
    if (_playbackLibraryRevision == libraryController.tracksRevision) return;
    _playbackLibraryRevision = libraryController.tracksRevision;
    playbackCoordinator.updateLibraryTracks(libraryController.effectiveTracks);
  }

  Future<LocalFolderRelocationOutcome?> relocateLocalFolder(
    String oldRoot,
    String newRoot,
  ) {
    // Reserve the operation synchronously in the library before an offline
    // directory picker or plan can start on the next event-loop turn.
    if (offlineDirectory?.busy ?? false) {
      return Future.error(
        const LocalFolderRelocationException('离线目录计划正在保存，请稍后重新定位音乐文件夹'),
      );
    }
    _requireInteractiveActive();
    return playbackCoordinator.withAcceptedContinuation(
      (playback) => libraryController.relocateLocalFolder(
        oldRoot,
        newRoot,
        runWithPlayback: (affectedTrackIds, commit) async {
          await playback.withLocalSourceRelocation<int>(
            affectedTrackIds: affectedTrackIds,
            commit: () async => (value: 0, tracks: await commit()),
          );
        },
      ),
    );
  }

  /// Creates the full production dependency graph for Windows/Linux/Android.
  static Future<AppDependencies> createLive({
    required AppProcessServices process,
    AppGraphEnvironment environment = const AppGraphEnvironment(),
  }) async => (await _build(
    process: process,
    environment: environment,
    lifecycle: RuntimeGraphLifecycle.active(),
  )).dependencies;

  /// Build under an externally owned, exact maintenance capability. This
  /// returns no ordinary account/player/settings/download controls. Activation
  /// and runtime replacement are intentionally a separate host transaction.
  static Future<PreparedAppGraph> prepareLive({
    required AppProcessServices process,
    required BackupRestoreMaintenanceLease maintenanceLease,
    AppGraphEnvironment environment = const AppGraphEnvironment(),
  }) async {
    final lifecycle = RuntimeGraphLifecycle.preparing();
    final built = await _build(
      process: process,
      environment: environment,
      lifecycle: lifecycle,
      maintenanceLease: maintenanceLease,
    );
    try {
      lifecycle.markPrepared();
      late final AppGraphResidence residence;
      final candidate = PreparedAppGraph.internal(
        dependencies: built.dependencies,
        lifecycle: lifecycle,
        snapshot: built.preparation!,
        session: built.session,
        onClosed: () => residence.release(),
        activate: built.activate!,
        onActivated: built.dependencies._startRestoredGraphBackgroundWork,
        closeDependencies: built.closeCandidate!,
        transferOwnership: () {
          residence.transferRetirement(built.dependencies.dispose);
          built.dependencies._processResidence = residence;
        },
      );
      residence = built.construction!.completeRetained(candidate.close);
      return candidate;
    } catch (_) {
      try {
        await built.construction!.rollback();
      } catch (_) {
        debugPrint('候选播放器的构造资源收尾未确认');
      }
      rethrow;
    }
  }

  static Future<_BuiltAppGraph> _build({
    required AppProcessServices process,
    required AppGraphEnvironment environment,
    required RuntimeGraphLifecycle lifecycle,
    BackupRestoreMaintenanceLease? maintenanceLease,
  }) async {
    final prepared = maintenanceLease != null;
    final cleanup = AppGraphCleanup();
    final construction = process.retainGraphConstruction(cleanup.close);
    try {
      final preferences = await environment.loadPreferences();
      final database = await environment.openDatabase();
      cleanup.database = database.close;
      // A partially confirmed restore must finish before settings, session,
      // catalog and Owner consumers can observe or overwrite its target.
      MusicDatabasePreparationSnapshot? preparation;
      String? preparedPreferences;
      PlaybackSessionSnapshot? preparedSession;
      if (prepared) {
        await preferences.withExportSnapshot((settings) async {
          preparation = await database.captureGraphPreparation(
            maintenanceLease,
          );
          preparedPreferences = BackupArchiveCodec.encodePreferences(settings);
          preparedSession = settings.playbackSession;
        });
      } else {
        await BackupRestoreService(
          database: database,
          preferences: preferences,
        ).recoverPending();
      }
      final supportDir = await environment.supportDirectory();
      final coverCacheDir = Directory(p.join(supportDir.path, 'covers'));
      final defaultOfflineDirectory = Directory(
        p.join(supportDir.path, 'offline_audio'),
      );
      late final LibraryController libraryController;
      final offlineDirectory = Platform.isWindows || Platform.isLinux
          ? OfflineDirectoryController(
              preferences: preferences,
              coordinator: OfflineDirectoryCoordinator(
                supportDirectory: supportDir,
                defaultDirectory: defaultOfflineDirectory,
              ),
              localLibraryRoots: () => libraryController.localFolders,
              localLibraryMutationInProgress: () =>
                  libraryController.isRelocatingLocalFolder,
            )
          : null;
      cleanup.offlineDirectory = offlineDirectory?.close;

      final Open115Client? client;
      final Cloud115Account authSession;
      final Cloud115Gateway ownedGateway;
      final void Function() disposeOwnedGateway;
      final AndroidUiOwner? androidOwner;
      if (Platform.isAndroid) {
        androidOwner = AndroidUiOwner(
          initialAppId: preferences.open115AppId,
          reloadCatalog: (minimumRevision) =>
              lifecycle.phase == RuntimeGraphPhase.activating
              ? libraryController.reloadCatalogForActivation(
                  minimumRevision: minimumRevision,
                  readCatalog: database.getCatalogSnapshot,
                )
              : libraryController.reloadCatalog(
                  minimumRevision: minimumRevision,
                ),
        );
        cleanup.owner = androidOwner.close;
        client = null;
        authSession = androidOwner.account;
        ownedGateway = androidOwner.gateway;
        disposeOwnedGateway = androidOwner.gateway.dispose;
      } else {
        androidOwner = null;
        final directClient = Open115Client();
        client = directClient;
        cleanup.client = directClient.dispose;
        final account = AuthSession(
          tokenStore: DesktopTokenStore(supportDirectory: supportDir),
          client: directClient,
          appId: preferences.open115AppId,
        );
        authSession = account;
        cleanup.account = account.dispose;
        final directGateway = Open115Gateway(
          authSession: account,
          client: directClient,
          metadataReader: CloudAudioMetadataReader(
            cacheDirectory: Directory(
              p.join(supportDir.path, 'cloud_metadata'),
            ),
          ),
        );
        ownedGateway = directGateway;
        disposeOwnedGateway = directGateway.dispose;
        cleanup.gateway = directGateway.dispose;
      }
      final gateway =
          environment.decorateGateway?.call(ownedGateway) ?? ownedGateway;
      final metadataReader = LocalMetadataReader(
        coverCacheDirectory: coverCacheDir,
      );
      final safLibrary = Platform.isAndroid
          ? AndroidSafLibrary(
              snapshotReader: CloudAudioMetadataReader(
                cacheDirectory: Directory(
                  p.join(supportDir.path, 'saf_metadata'),
                ),
              ),
            )
          : null;
      cleanup.saf = safLibrary?.dispose;
      final scanner = LocalLibraryScanner(
        metadataReader: metadataReader,
        safLibrary: safLibrary,
        excludedDirectories: () =>
            offlineDirectory?.managedRoots ?? [defaultOfflineDirectory.path],
      );
      final repository = TuneberthLibraryRepository(
        database: database,
        cloudGateway: gateway,
        localScanner: scanner,
      );
      libraryController = LibraryController(
        authSession: authSession,
        repository: repository,
        preferences: preferences,
        lifecycle: lifecycle,
      );
      cleanup.library = () async {
        libraryController.dispose();
        await libraryController.close();
      };
      // Roots and relocated paths share SQLite authority. Repair the preferences
      // mirror before download overlap checks and before restoring a saved queue.
      if (prepared) {
        libraryController.hydratePreparedSnapshot(
          catalog: preparation!.catalog,
          local: preparation!.local,
        );
      } else {
        await libraryController.restoreLocalSources();
      }
      final publication = androidOwner == null
          ? OfflineCatalogPublication.forGraph(
              repository: repository,
              database: database,
              library: libraryController,
              lifecycle: lifecycle,
            )
          : null;
      var offlineRollbackUnconfirmed = false;
      OfflineDownloadManager? desktopDownloads;
      Future<OfflineDownloadManager> openOfflineManager(
        Directory directory, [
        OfflineDirectoryLease? lease,
      ]) async {
        if (offlineRollbackUnconfirmed) {
          // A migration may try its source fallback after a target factory
          // throws. That is not permission to overwrite an uncertain owner.
          throw StateError('离线下载初始化资源尚未确认释放');
        }
        final manager = OfflineDownloadManager(
          directory: directory,
          directoryLease: lease,
          requireCatalogSync: true,
          storageQuotaBytes: preferences.offlineStorageQuotaBytes,
          saveStorageQuota: preferences.setOfflineStorageQuotaBytes,
          accountId: () =>
              authSession.isConnected ? authSession.user?.userId : null,
          sessionEpoch: () => authSession.sessionEpoch,
          authorizationGeneration: Platform.isAndroid
              ? () => authSession.authorizationGeneration
              : null,
          resolveSource: (track, forceRefresh) {
            gateway.registerKnownTrack(track);
            return gateway.resolvePlayback(
              track.id,
              pickCode: track.pickCode,
              forceRefresh: forceRefresh,
            );
          },
          onCompletedTracksChanged: publication!.publish,
          executionPermitted: !prepared,
        );
        if (prepared) desktopDownloads = manager;
        // Retain even a partially initialized manager until its exact release
        // confirms. A failed close cannot become an unavailable/null fallback.
        cleanup.downloads = manager.close;
        try {
          await manager.initialize();
          return manager;
        } catch (_) {
          try {
            await manager.close();
            cleanup.downloads = null;
          } catch (_) {
            offlineRollbackUnconfirmed = true;
          }
          rethrow;
        }
      }

      final OfflineDownloads? offlineDownloads;
      if (androidOwner != null) {
        // The UI owns a separate SQLite connection and only reloads commits
        // acknowledged by the headless owner; it never replays its projection.
        offlineDownloads = androidOwner.downloads;
        if (!prepared) await androidOwner.initialize();
      } else if (prepared) {
        offlineDownloads = null;
      } else {
        try {
          desktopDownloads = offlineDirectory == null
              ? await openOfflineManager(defaultOfflineDirectory)
              : await offlineDirectory.openAtStartup<OfflineDownloadManager>(
                  hasExistingOfflineTracks: (await database.getTracksBySource(
                    MusicSourceType.offline,
                  )).isNotEmpty,
                  reconcileCatalog: publication!.publish,
                  openManager: (directory, lease) =>
                      openOfflineManager(directory, lease),
                );
        } catch (_) {
          if (offlineRollbackUnconfirmed) rethrow;
          // A full/unavailable download directory must not prevent access to the
          // rest of the player. Never print an exception containing a local path
          // or a credential-bearing transport detail.
          desktopDownloads = null;
          debugPrint('离线存储暂不可用，其他播放器功能仍可使用');
        }
        offlineDownloads = desktopDownloads;
        cleanup.downloads = desktopDownloads?.close;
      }
      final createAudio = environment.createAudio;
      final AppGraphAudio? suppliedAudio;
      final _NativePlaybackAudio? nativeAudio;
      final MediaKitPlaybackEngine? nativeEngine;
      PlaybackEngine engine;
      if (createAudio == null) {
        MediaKitPlaybackEngine.ensureInitialized();
        suppliedAudio = null;
        nativeAudio = _NativePlaybackAudio(
          gateway: gateway,
          enableCompositeSettings: Platform.isWindows,
        );
        cleanup.nativeAudio = nativeAudio.closeAfterInitializationFailure;
        nativeEngine = nativeAudio.createDeck();
        engine = nativeEngine;
      } else {
        nativeAudio = null;
        nativeEngine = null;
        suppliedAudio = await createAudio(gateway);
        engine = suppliedAudio.engine;
        cleanup.nativeAudio = suppliedAudio.closeSettings;
      }
      cleanup.engine = () => engine.dispose();
      final equalizer = EqualizerController(
        backend:
            suppliedAudio?.equalizer ??
            nativeAudio?.settings?.equalizerBackend ??
            nativeEngine?.equalizerBackend,
        initialSettings: preferences.equalizer,
        saveSettings: preferences.setEqualizer,
      );
      cleanup.equalizer = equalizer.close;
      final replayGain = ReplayGainController(
        backend:
            suppliedAudio?.replayGain ??
            nativeAudio?.settings?.replayGainBackend ??
            nativeEngine?.replayGainBackend,
        initialSettings: preferences.replayGain,
        saveSettings: preferences.setReplayGain,
      );
      cleanup.replayGain = replayGain.close;
      if (nativeAudio?.settings != null) {
        // Establish the primary's shared DSP generation before the coordinator
        // can restore a playback rate or issue any play intent.
        await nativeAudio!.configureDeck(nativeEngine!);
      }
      await equalizer.initialize();
      await replayGain.initialize();
      if (prepared &&
          ((equalizer.supported && equalizer.errorMessage != null) ||
              (replayGain.supported && replayGain.errorMessage != null))) {
        throw StateError('候选播放器音效设置尚未确认');
      }
      final settings = nativeAudio?.settings;
      if (settings != null) {
        engine = CrossfadePlaybackEngine(
          primary: nativeEngine!,
          createStandby: nativeAudio!.createDeck,
          configureDeck: nativeAudio.configureDeck,
          runWhenSettingsConfirmed: settings.runWhenConfirmed,
          onDeckDisposed: nativeAudio.onDeckDisposed,
          outputCapability: const CrossfadeCapability(
            available: true,
            outputVerified: false,
            unavailableReason: 'Windows 本机文件交叉淡化为实验功能，尚未验证所有音频设备',
          ),
        );
      }
      if (Platform.isAndroid) {
        engine = SafPlaybackEngine(engine: engine, library: safLibrary!);
        engine = AudioFocusPlaybackEngine(
          engine: engine,
          session: await AudioSessionFocus.create(),
        );
      }
      final mediaSession = await process.acquireMediaSession(
        activate: !prepared,
      );
      cleanup.mediaSession = mediaSession.dispose;
      final playbackCoordinator = PlaybackCoordinator(
        engine: engine,
        cloudGateway: gateway,
        repository: repository,
        preferences: preferences,
        mediaSession: mediaSession,
        offlineDownloads: offlineDownloads,
        lifecycle: lifecycle,
      );
      cleanup.playback = playbackCoordinator.close;
      cleanup.playbackDrainConfirmed = () =>
          playbackCoordinator.hasDrainedNonMediaOperations;
      cleanup.mediaSession =
          null; // The coordinator now owns the media session.
      final crossfade = CrossfadeController(
        // Android wrappers expose the optional forwarding interface even when
        // their raw single player cannot overlap. Platform admission stays here.
        backend: Platform.isWindows && engine is CrossfadeControl
            ? engine as CrossfadeControl
            : null,
        initialSettings: preferences.crossfade,
        saveSettings: preferences.setCrossfade,
        applySettings: prepared
            ? null
            : playbackCoordinator.setCrossfadeSettings,
        acceptOperation: prepared
            ? null
            : (operation) => playbackCoordinator.withAcceptedContinuation(
                (playback) => operation(playback.setCrossfadeSettings),
              ),
        lifecycle: lifecycle,
      );
      cleanup.crossfade = crossfade.close;
      await crossfade.initialize();
      if (prepared && crossfade.supported && crossfade.errorMessage != null) {
        throw StateError('候选播放器交叉淡化设置尚未确认');
      }

      final audioInbox = prepared ? null : process.acquireAndroidAudioOpen();
      cleanup.audioInbox = audioInbox?.dispose;
      final deps = AppDependencies(
        preferences: preferences,
        database: database,
        open115Client: client,
        authSession: authSession,
        open115Gateway: gateway,
        libraryRepository: repository,
        libraryController: libraryController,
        playbackEngine: engine,
        playbackCoordinator: playbackCoordinator,
        safLibrary: safLibrary,
        offlineDownloads: offlineDownloads,
        closeOfflineDownloads: prepared && androidOwner == null
            ? () async => desktopDownloads?.close()
            : null,
        onOfflineSessionChanged: prepared && androidOwner == null
            ? () {
                final manager = desktopDownloads;
                manager?.cancelForSessionChange();
                if (manager != null) {
                  unawaited(
                    manager.resumeForegroundExecution().catchError((Object _) {
                      debugPrint('离线执行许可未能刷新，可在下载页面重试');
                    }),
                  );
                }
              }
            : null,
        offlineCatalogPublication: publication,
        saveAccountAppId: androidOwner?.account.saveAppId,
        ensureOwnerMaintenance: androidOwner == null
            ? null
            : () async {
                await process.ensureOwnerMaintenance();
              },
        offlineDirectory: offlineDirectory,
        equalizer: equalizer,
        replayGain: replayGain,
        crossfade: crossfade,
        invalidateCloudPlaybackSources:
            suppliedAudio?.invalidateSources ??
            nativeAudio?.invalidateHttpSources,
        closePlaybackSettings:
            suppliedAudio?.closeSettings ?? nativeAudio?.settings?.close,
        closeOwnerConnection: androidOwner?.close,
        disposeAuthSession: androidOwner?.account.dispose,
        disposeCloudGateway: disposeOwnedGateway,
        audioFilesAndroidOpen: audioInbox,
        lifecycle: lifecycle,
      );
      cleanup.audioInbox = deps.audioFiles.close;
      cleanup.mediaVerification = () async {
        await deps.mediaRelinkService?.close();
        await deps.mediaContentVerifier.close();
      };

      if (prepared) {
        await playbackCoordinator.hydratePreparedSession(
          snapshot: preparedSession,
          tracks: libraryController.effectiveTracks,
          trackReferences: preparation!.trackReferences,
        );
        // Async native setup cannot turn a released/replaced capability or a
        // changed preference target into a successfully prepared candidate.
        await preferences.withExportSnapshot((settings) async {
          final confirmed = await database.captureGraphPreparation(
            maintenanceLease,
          );
          if (confirmed.catalog.revision != preparation!.catalog.revision ||
              confirmed.local.revision != preparation!.local.revision ||
              BackupArchiveCodec.encodePreferences(settings) !=
                  preparedPreferences) {
            throw const BackupRestoreException('恢复数据已变化，请重新准备播放器', stale: true);
          }
        });
      } else {
        try {
          final restoration = await database.captureSessionRestoration();
          await playbackCoordinator.restoreSession(
            availableTracks: restoration.tracks,
            trackReferences: restoration.trackReferences,
          );
        } catch (error) {
          debugPrint('恢复播放会话失败：${error.runtimeType}');
        }

        // Hydrate cached SQLite library immediately and restore 115 session in background.
        unawaited(
          libraryController.initialize().catchError((Object _) {
            debugPrint('曲库初始化未完成，可刷新后重试');
          }),
        );
        if (androidOwner == null) {
          unawaited(
            deps.authSession.restore().catchError((Object _) {
              debugPrint('115 登录信息恢复未完成，可在设置中重试');
            }),
          );
        }
      }

      Future<void> Function()? activate;
      Future<void> Function()? closeCandidate;
      if (prepared) {
        var releaseAttempted = false;
        var released = false;
        var downloadsInstalled = androidOwner != null;
        var downloadsInitializationFailed = false;
        var inboxInstalled = false;
        final applyCrossfade = playbackCoordinator.setCrossfadeSettings;
        Future<void> acceptCrossfade(
          Future<void> Function(Future<void> Function(CrossfadeSettings))
          operation,
        ) => playbackCoordinator.withAcceptedContinuation(
          (playback) => operation(playback.setCrossfadeSettings),
        );
        activate = () async {
          if (!released) {
            if (!releaseAttempted) {
              // Final preparation confirmation precedes the first release. A
              // lost release ACK must retry that exact release, not require a
              // lease which may already have been durably removed.
              await preferences.withExportSnapshot((settings) async {
                final confirmed = await database.captureGraphPreparation(
                  maintenanceLease,
                );
                if (confirmed.catalog.revision !=
                        preparation!.catalog.revision ||
                    confirmed.local.revision != preparation!.local.revision ||
                    BackupArchiveCodec.encodePreferences(settings) !=
                        preparedPreferences) {
                  throw const BackupRestoreException(
                    '恢复数据已变化，请重新准备播放器',
                    stale: true,
                  );
                }
              });
              releaseAttempted = true;
            }
            if (androidOwner == null) {
              final status = await database.releaseBackupRestoreMaintenance(
                maintenanceLease,
              );
              if (status.blocked) {
                throw const BackupRestoreException('恢复维护释放尚未确认');
              }
            } else {
              final owner = await process.ensureOwnerMaintenance();
              final status = await owner.release(maintenanceLease);
              if (status.recoveryRequired ||
                  status.persistentBlocked ||
                  owner.releaseNeedsConfirmation) {
                throw const BackupRestoreException('Android 恢复维护释放尚未确认');
              }
            }
            released = true;
          }
          await database.confirmPreparedGraphMaintenanceReleased(
            maintenanceLease,
          );
          await libraryController.initializeForActivation(
            readCatalog: database.getCatalogSnapshot,
          );
          if (androidOwner != null) {
            await androidOwner.initializeForActivation(
              expectedBootId: maintenanceLease.bootId,
            );
          } else if (!downloadsInstalled) {
            // A failed acquisition retains its exact manager until close is
            // confirmed. Retrying cannot create a competing directory owner.
            if (downloadsInitializationFailed) {
              await desktopDownloads?.close();
              desktopDownloads = null;
              offlineRollbackUnconfirmed = false;
              downloadsInitializationFailed = false;
            }
            try {
              desktopDownloads = offlineDirectory == null
                  ? await openOfflineManager(defaultOfflineDirectory)
                  : await offlineDirectory
                        .openAtStartup<OfflineDownloadManager>(
                          hasExistingOfflineTracks:
                              (await database.getTracksBySource(
                                MusicSourceType.offline,
                              )).isNotEmpty,
                          reconcileCatalog: publication!.publish,
                          openManager: (directory, lease) =>
                              openOfflineManager(directory, lease),
                        );
            } catch (_) {
              downloadsInitializationFailed = true;
              rethrow;
            }
            deps._installDownloadsForActivation(desktopDownloads!);
            downloadsInstalled = true;
          }
          await libraryController.reloadCatalogForActivation(
            minimumRevision: await database.getCatalogRevision(),
            readCatalog: database.getCatalogSnapshot,
          );
          // Registration is deferred until maintenance is positively released.
          // It supplies identity hints, never authorization or a media load.
          for (final track in libraryController.rawTracks) {
            if (track.isCloud) gateway.registerKnownTrack(track);
          }
          playbackCoordinator.refreshPreparedCatalogForActivation(
            libraryController.effectiveTracks,
          );
          // The strict activation snapshot already uses this catalog. A later
          // loading/account notification with the same revision must not
          // enqueue a second, ordinary media publication after activation.
          deps._playbackLibraryRevision = libraryController.tracksRevision;
          crossfade.installOperationHandlersForActivation(
            applySettings: applyCrossfade,
            acceptOperation: acceptCrossfade,
          );
          if (!inboxInstalled) {
            final inbox = process.acquireAndroidAudioOpen();
            if (inbox != null) {
              deps.audioFiles.installAndroidOpenForActivation(inbox);
            }
            inboxInstalled = true;
          }
          await mediaSession.activate();
          await playbackCoordinator.publishActivationSnapshot();
          await database.confirmPreparedGraphMaintenanceReleased(
            maintenanceLease,
          );
        };
        closeCandidate = () async {
          // Unpublished downloads never receive execution permission. Their
          // initialization can nevertheless own real manifest/catalog writes;
          // first stop that exact producer, then settle its independent lane.
          // A historical catalog ACK failure does not represent a live writer
          // after the manager closed. A later graph reconciles durable files.
          if (!deps._downloadsClosed) {
            await desktopDownloads?.close();
            deps._downloadsClosed = true;
          }
          try {
            await publication?.sealAndDrain();
          } catch (_) {
            debugPrint('候选离线曲库发布未能确认，已等待写入结束');
          }
          await deps._startDisposal(strict: true);
        };
      }
      if (!prepared) {
        deps._processResidence = construction.completeRetained(deps.dispose);
      }
      return _BuiltAppGraph(
        deps,
        preparation,
        preparedSession,
        prepared ? construction : null,
        activate,
        closeCandidate,
      );
    } catch (_) {
      try {
        await construction.rollback();
      } catch (_) {
        // The process retains this exact rollback owner. Failed native cleanup
        // cannot release its desktop election lock or create another graph.
        debugPrint('播放器初始化失败后的资源收尾未确认');
      }
      rethrow;
    }
  }

  /// Creates a lightweight, self-contained dependency graph suitable for widget
  /// tests and preview runs without native player or disk side effects.
  static AppDependencies createInMemory({
    TokenStore? tokenStore,
    Open115Client? open115Client,
    PlaybackEngine? playbackEngine,
    AppPreferences? preferences,
    MusicDatabase? database,
    AndroidSafLibrary? safLibrary,
    CloudAudioMetadataReader? cloudMetadataReader,
    SystemMediaSession mediaSession = const NoopSystemMediaSession(),
    OfflineDownloads? offlineDownloads,
    Future<void> Function()? closeOfflineDownloads,
    void Function()? onOfflineSessionChanged,
    OfflineDirectoryController? offlineDirectory,
    AudioEqualizerBackend? equalizerBackend,
    AudioReplayGainBackend? replayGainBackend,
    Future<void> Function()? invalidateCloudPlaybackSources,
    Future<void> Function()? closePlaybackSettings,
    Future<void> Function()? closeOwnerConnection,
    AudioFilesPicker? audioFilesPicker,
    AndroidAudioOpenConnection? audioFilesAndroidOpen,
    MediaRelinkContentVerifier? mediaContentVerifier,
  }) {
    final lifecycle = RuntimeGraphLifecycle.active();
    final client = open115Client ?? Open115Client();
    final authSession = AuthSession(
      tokenStore: tokenStore ?? InMemoryTokenStore(),
      client: client,
      appId: preferences?.open115AppId ?? Open115Config.defaultAppId,
    );
    final gateway = Open115Gateway(
      authSession: authSession,
      client: client,
      metadataReader: cloudMetadataReader,
    );
    final repository = database == null
        ? null
        : TuneberthLibraryRepository(
            database: database,
            cloudGateway: gateway,
            localScanner: LocalLibraryScanner(
              metadataReader: LocalMetadataReader(),
              excludedDirectories: () =>
                  offlineDirectory?.managedRoots ?? const [],
            ),
          );
    final libraryController = LibraryController(
      authSession: authSession,
      repository: repository,
      preferences: preferences,
      lifecycle: lifecycle,
    );
    final engine = playbackEngine ?? NoopPlaybackEngine();
    final equalizer = equalizerBackend == null
        ? null
        : EqualizerController(
            backend: equalizerBackend,
            initialSettings: preferences?.equalizer,
            saveSettings: preferences?.setEqualizer,
          );
    final playbackCoordinator = PlaybackCoordinator(
      engine: engine,
      cloudGateway: gateway,
      repository: repository,
      preferences: preferences,
      mediaSession: mediaSession,
      offlineDownloads: offlineDownloads,
      lifecycle: lifecycle,
    );

    final replayGain = replayGainBackend == null
        ? null
        : ReplayGainController(
            backend: replayGainBackend,
            initialSettings: preferences?.replayGain,
            saveSettings: preferences?.setReplayGain,
          );
    final crossfade = CrossfadeController(
      backend: engine is CrossfadeControl ? engine as CrossfadeControl : null,
      initialSettings: preferences?.crossfade,
      saveSettings: preferences?.setCrossfade,
      applySettings: playbackCoordinator.setCrossfadeSettings,
      acceptOperation: (operation) =>
          playbackCoordinator.withAcceptedContinuation(
            (playback) => operation(playback.setCrossfadeSettings),
          ),
    );

    return AppDependencies(
      preferences: preferences,
      database: database,
      open115Client: client,
      authSession: authSession,
      open115Gateway: gateway,
      libraryRepository: repository,
      libraryController: libraryController,
      playbackEngine: engine,
      playbackCoordinator: playbackCoordinator,
      offlineDownloads: offlineDownloads,
      offlineDirectory: offlineDirectory,
      equalizer: equalizer,
      replayGain: replayGain,
      crossfade: crossfade,
      invalidateCloudPlaybackSources: invalidateCloudPlaybackSources,
      closePlaybackSettings: closePlaybackSettings,
      closeOwnerConnection: closeOwnerConnection,
      audioFilesPicker: audioFilesPicker,
      audioFilesAndroidOpen: audioFilesAndroidOpen,
      mediaContentVerifier: mediaContentVerifier,
      safLibrary: safLibrary,
      closeOfflineDownloads: closeOfflineDownloads,
      onOfflineSessionChanged: onOfflineSessionChanged,
      lifecycle: lifecycle,
    );
  }

  Future<void> dispose() {
    if (_restoreRetirementStarted) return retireForRestore();
    return _startDisposal(strict: false);
  }

  Future<void> _startDisposal({required bool strict}) {
    final existing = _disposal;
    if (existing != null) return existing;
    final completion = Completer<void>();
    _disposal = completion.future;
    // Widget disposal may intentionally be fire-and-forget. Observe errors
    // internally while preserving the original failed Future for its owner.
    completion.future.ignore();
    _beginExternalRetirement();
    if (!strict) {
      // Final shutdown keeps the ordinary controller close/error policy.
      // Accepted Owner commands may still need the active library to confirm
      // their catalog revision, so defer that fence until their full drain.
      crossfade?.beginRetirement();
      equalizer?.beginRetirement();
      replayGain?.beginRetirement();
      audioFiles.beginRetirement();
    }
    unawaited(() async {
      try {
        await _dispose(strict: strict);
        completion.complete();
      } catch (error, stack) {
        if ((strict || !_resourcesReleased) &&
            identical(_disposal, completion.future)) {
          _disposal = null;
        }
        completion.completeError(error, stack);
      }
    }());
    return completion.future;
  }

  Future<void> _releaseResource(
    String name,
    FutureOr<void> Function() release,
  ) async {
    if (_releasedResources.contains(name)) return;
    await Future<void>.sync(release);
    _releasedResources.add(name);
  }

  Future<void> _dispose({required bool strict}) async {
    await _releaseResource('media-relink', () async {
      await mediaRelinkService?.close();
    });
    await _releaseResource('media-verification', mediaContentVerifier.close);
    if (_interactiveRetirementStarted) await drainInteractiveForRetirement();
    if (!strict) {
      // These views own the complete public command, including an Owner ACK's
      // later projection reload. Closing the underlying client or download
      // manager first can invalidate already committed commands.
      await _releaseResource('external-command-drain', () async {
        await Future.wait([
          _settleForShutdown(_accountCommands.drainAccepted),
          _settleForShutdown(_gatewayCommands.drainAccepted),
          if (_downloadCommands != null)
            _settleForShutdown(_downloadCommands!.drainAccepted),
        ]);
      });
      // Every admitted external command has now completed its projection
      // handoff. Retain canPersist for accepted graph continuations while
      // preventing new controls and automatic successors during final close.
      _lifecycle.retire();
      libraryController.beginRetirement();
    }
    await _releaseResource('account-listener', () {
      authSession.removeListener(_onAuthSessionChanged);
    });
    await _releaseResource('audio-inbox', audioFiles.close);
    await _releaseResource('library-listener', () {
      libraryController.removeListener(_refreshPlaybackMetadata);
      libraryController.dispose();
    });
    await _releaseResource('library', libraryController.close);
    Object? mediaSessionCloseError;
    StackTrace? mediaSessionCloseStack;
    try {
      await _releaseResource('playback', playbackCoordinator.close);
    } catch (error, stackTrace) {
      if (!playbackCoordinator.hasDrainedNonMediaOperations) rethrow;
      // Optional OS controls must not leave the actual player running during
      // shutdown. Preserve the failure for the owner after releasing audio.
      mediaSessionCloseError = error;
      mediaSessionCloseStack = stackTrace;
    }
    await _releaseResource('crossfade', () async => crossfade?.close());
    await _releaseResource('equalizer', () async => equalizer?.close());
    await _releaseResource('replay-gain', () async => replayGain?.close());
    await _releaseResource('native-audio', playbackEngine.dispose);
    // A failed native disposal deliberately retains its settings participant.
    // Closing this owner earlier would lose the health gate for a live deck.
    await _releaseResource('audio-settings', () async {
      await closePlaybackSettings?.call();
    });
    // Raw playback continuations may still resolve or repair an offline file.
    // Only close its manager after those consumers have actually stopped.
    if (!_downloadsClosed) {
      try {
        await _closeOfflineDownloads?.call();
        _downloadsClosed = true;
      } catch (_) {
        if (strict) rethrow;
        // Ordinary final exit retains its historical storage-error policy.
        debugPrint('离线任务收尾失败，未完成下载将在下次启动后标为可重试');
      }
    }
    try {
      await _releaseResource('offline-directory', () async {
        await offlineDirectory?.close();
      });
    } catch (_) {
      if (strict) rethrow;
      debugPrint('离线目录锁收尾失败');
    }
    await _releaseResource('saf', () async => safLibrary?.dispose());
    if (!strict) {
      await _releaseResource('final-catalog-drain', () async {
        await _settleForShutdown(() async {
          await _offlineCatalogPublication?.sealAndDrain();
        });
      });
      await _releaseResource('raw-account-drain', () async {
        final account = _rawAuthSession;
        if (account is AuthSession) {
          // Public calls, native playback, download source continuations and
          // cold startup restoration all retain this raw account owner.
          await _settleForShutdown(account.drainForRetirement);
        }
      });
      await _releaseResource('final-preferences-drain', () async {
        await _settleForShutdown(() async {
          await _preferencesWriter?.drainAcceptedWrites();
        });
      });
    }
    await _releaseResource('gateway', () => _disposeCloudGateway?.call());
    await _releaseResource('account', () => _disposeAuthSession?.call());
    await _releaseResource('client', () => _open115Client?.dispose());
    await _releaseResource('owner', () async => closeOwnerConnection?.call());
    await _releaseResource('database', () async => database?.close());
    _resourcesReleased = true;
    if (_interactiveRetirementStarted &&
        _lifecycle.phase == RuntimeGraphPhase.retiring) {
      _lifecycle.finishRetirement();
    }
    _processResidence?.release();
    if (mediaSessionCloseError != null) {
      Error.throwWithStackTrace(
        mediaSessionCloseError,
        mediaSessionCloseStack!,
      );
    }
  }

  Future<void> _settleForShutdown(Future<void> Function() settle) async {
    try {
      await settle();
    } catch (_) {
      // These drain APIs report historical durable uncertainty only after
      // their real operations settle. Final exit may release resources then;
      // a restore still uses the strict path and must retain that failure.
      debugPrint('部分数据收尾未能确认，已等待操作结束；下次启动后可重试');
    }
  }
}

final class _BuiltAppGraph {
  const _BuiltAppGraph(
    this.dependencies,
    this.preparation,
    this.session,
    this.construction,
    this.activate,
    this.closeCandidate,
  );

  final AppDependencies dependencies;
  final MusicDatabasePreparationSnapshot? preparation;
  final PlaybackSessionSnapshot? session;
  final AppGraphConstruction? construction;
  final Future<void> Function()? activate;
  final Future<void> Function()? closeCandidate;
}

/// Owns native per-deck resources. A second player never shares a transport
/// lease registry or HTTP bridge with the primary player.
final class _NativePlaybackAudio {
  _NativePlaybackAudio({
    required this.gateway,
    required bool enableCompositeSettings,
  }) : settings = enableCompositeSettings ? CompositeAudioSettings() : null;

  final Cloud115Gateway gateway;
  final CompositeAudioSettings? settings;
  final _players = Map<MediaKitPlaybackEngine, Player>.identity();
  final _registered = Set<MediaKitPlaybackEngine>.identity();

  MediaKitPlaybackEngine createDeck() {
    final player = Player(
      configuration: const PlayerConfiguration(title: 'Tuneberth', osc: false),
    );
    final engine = MediaKitPlaybackEngine(
      player: player,
      httpSourceBridge: PlaybackHttpSourceBridge(),
      httpSessionEpoch: () => gateway.sessionEpoch,
      resolveHttpSource: (source, forceRefresh) =>
          gateway.resolvePlayback(source.trackId, forceRefresh: forceRefresh),
    );
    _players[engine] = player;
    return engine;
  }

  Future<void> configureDeck(CrossfadeDeck deck) async {
    if (deck is! MediaKitPlaybackEngine || !_players.containsKey(deck)) {
      throw StateError('Unknown native audio deck');
    }
    if (_registered.contains(deck)) return;
    final owner = settings;
    final native = _players[deck]!.platform;
    if (owner == null || native is! NativePlayer) {
      throw StateError('Native crossfade audio settings are unavailable');
    }
    await deck.initializeNativeCapabilities();
    await owner.register(
      CompositeAudioSettingsParticipant(
        id: deck,
        equalizer: deck.equalizerBackend as MpvEqualizerBackend,
        replayGain: deck.replayGainBackend as MpvReplayGainBackend,
        confirmSilent: () async {
          await deck.pause();
          await deck.setTransitionGain(0);
          if (await native.getProperty('pause') != 'yes' ||
              !deck.transitionGainConfirmed ||
              double.tryParse(await native.getProperty('volume')) != 0) {
            throw StateError('Silent native audio deck was not confirmed');
          }
        },
        pause: deck.pause,
      ),
    );
    _registered.add(deck);
  }

  Future<void> onDeckDisposed(CrossfadeDeck deck) async {
    await settings?.unregister(deck);
    _registered.remove(deck);
    _players.remove(deck);
  }

  Future<void> invalidateHttpSources() async {
    // Invoke every invalidation before awaiting so another deck cannot retain
    // an old account's lease while the first native reader finishes closing.
    final invalidations = [
      for (final deck in _players.keys.toList()) deck.invalidateHttpSources(),
    ];
    await Future.wait(invalidations);
  }

  Future<void> closeAfterInitializationFailure() async {
    Object? failure;
    StackTrace? failureStack;
    for (final deck in _players.keys.toList()) {
      try {
        await deck.dispose();
        await onDeckDisposed(deck);
      } catch (error, stack) {
        // Do not claim retirement or unregister a native owner that failed.
        failure ??= error;
        failureStack ??= stack;
      }
    }
    if (_players.isEmpty) await settings?.close();
    if (failure != null) Error.throwWithStackTrace(failure, failureStack!);
  }
}
