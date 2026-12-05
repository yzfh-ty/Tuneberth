import 'dart:async';
import 'dart:io';

import '../core/backup/backup_restore_service.dart';

import 'package:flutter/foundation.dart';
import 'package:media_kit/media_kit.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../core/auth/auth_session.dart';
import '../core/auth/cloud115_account.dart';
import '../core/auth/token_store.dart';
import '../core/network/open115_client.dart';
import '../core/network/open115_config.dart';
import '../core/network/open115_gateway.dart';
import '../core/network/cloud115_gateway.dart';
import '../core/platform/desktop_instance.dart';
import '../core/storage/app_preferences.dart';
import '../core/storage/music_database.dart';
import '../features/library/data/cloud_audio_metadata_reader.dart';
import '../features/library/data/local_library_scanner.dart';
import '../features/library/data/android_saf_library.dart';
import '../features/library/data/local_metadata_reader.dart';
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
import '../features/playback/data/audio_service_media_session.dart';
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
import '../features/playback/domain/equalizer_settings.dart';
import '../features/playback/domain/replay_gain_settings.dart';
import '../features/playback/domain/system_media_session.dart';
import '../features/playback/presentation/crossfade_controller.dart';
import '../features/playback/presentation/equalizer_controller.dart';
import '../features/playback/presentation/replay_gain_controller.dart';
import '../features/playback/presentation/playback_coordinator.dart';
import 'android_ui_owner.dart';

/// Holds wired application services and manages graceful resource disposal.
class AppDependencies {
  AppDependencies({
    required this.preferences,
    required this.database,
    this._open115Client,
    required this.authSession,
    required this.open115Gateway,
    required this.libraryRepository,
    required this.libraryController,
    required this.playbackEngine,
    required this.playbackCoordinator,
    this.safLibrary,
    this.offlineDownloads,
    Future<void> Function()? closeOfflineDownloads,
    void Function()? onOfflineSessionChanged,
    this.offlineDirectory,
    this.equalizer,
    this.replayGain,
    this.crossfade,
    this.invalidateCloudPlaybackSources,
    this.closePlaybackSettings,
    this.closeOwnerConnection,
    this.desktopInstance,
    void Function()? disposeAuthSession,
    void Function()? disposeCloudGateway,
    AudioFilesPicker? audioFilesPicker,
  }) : _disposeAuthSession =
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
    audioFiles = AudioFileOpenController(
      library: libraryController,
      playback: playbackCoordinator,
      safLibrary: safLibrary,
      picker: audioFilesPicker,
    );
    libraryController.addListener(_refreshPlaybackMetadata);
    _authSessionEpoch = authSession.sessionEpoch;
    authSession.addListener(_onAuthSessionChanged);
  }

  final AppPreferences? preferences;
  final MusicDatabase? database;
  final Open115Client? _open115Client;
  final Cloud115Account authSession;
  final Cloud115Gateway open115Gateway;
  final void Function()? _disposeAuthSession;
  final void Function()? _disposeCloudGateway;
  final TuneberthLibraryRepository? libraryRepository;
  final LibraryController libraryController;
  final PlaybackEngine playbackEngine;
  final PlaybackCoordinator playbackCoordinator;
  late final AudioFileOpenController audioFiles;
  final AndroidSafLibrary? safLibrary;
  final OfflineDownloads? offlineDownloads;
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
  final DesktopInstance? desktopInstance;
  int _playbackLibraryRevision = -1;
  late int _authSessionEpoch;
  Future<void>? _disposal;
  bool _resourcesReleased = false;

  void _onAuthSessionChanged() {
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
    if (_playbackLibraryRevision == libraryController.tracksRevision) return;
    _playbackLibraryRevision = libraryController.tracksRevision;
    playbackCoordinator.updateLibraryTracks(libraryController.rawTracks);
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
    return libraryController.relocateLocalFolder(
      oldRoot,
      newRoot,
      runWithPlayback: (affectedTrackIds, commit) async {
        await playbackCoordinator.withLocalSourceRelocation<int>(
          affectedTrackIds: affectedTrackIds,
          commit: () async => (value: 0, tracks: await commit()),
        );
      },
    );
  }

  /// Creates the full production dependency graph for Windows/Linux/Android.
  static Future<AppDependencies> createLive({
    DesktopInstance? desktopInstance,
  }) async {
    MediaKitPlaybackEngine.ensureInitialized();
    final preferences = await AppPreferences.load();
    final database = await MusicDatabase.open();
    final cleanup = _InitializationCleanup();
    cleanup.database = database.close;
    try {
      // A partially confirmed restore must finish before settings, session,
      // catalog and Owner consumers can observe or overwrite its target.
      await BackupRestoreService(
        database: database,
        preferences: preferences,
      ).recoverPending();
      final supportDir = await getApplicationSupportDirectory();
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
      final Cloud115Gateway gateway;
      final AndroidUiOwner? androidOwner;
      if (Platform.isAndroid) {
        androidOwner = AndroidUiOwner(
          initialAppId: preferences.open115AppId,
          reloadCatalog: (minimumRevision) =>
              libraryController.reloadCatalog(minimumRevision: minimumRevision),
        );
        cleanup.owner = androidOwner.close;
        client = null;
        authSession = androidOwner.account;
        gateway = androidOwner.gateway;
        preferences.delegateOpen115AppIdWrites(androidOwner.account.saveAppId);
      } else {
        androidOwner = null;
        final directClient = Open115Client();
        client = directClient;
        cleanup.client = directClient.dispose;
        final account = AuthSession(
          tokenStore: SecureTokenStore(),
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
        gateway = directGateway;
        cleanup.gateway = directGateway.dispose;
      }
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
      );
      cleanup.library = () async {
        libraryController.dispose();
        await libraryController.close();
      };
      // Roots and relocated paths share SQLite authority. Repair the preferences
      // mirror before download overlap checks and before restoring a saved queue.
      await libraryController.restoreLocalSources();
      Future<OfflineDownloadManager> openOfflineManager(
        Directory directory, [
        OfflineDirectoryLease? lease,
      ]) async {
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
          onCompletedTracksChanged: libraryController.syncOfflineTracks,
        );
        try {
          await manager.initialize();
          return manager;
        } catch (_) {
          try {
            await manager.close();
          } catch (_) {}
          rethrow;
        }
      }

      final OfflineDownloads? offlineDownloads;
      OfflineDownloadManager? desktopDownloads;
      if (androidOwner != null) {
        // The UI owns a separate SQLite connection and only reloads commits
        // acknowledged by the headless owner; it never replays its projection.
        offlineDownloads = androidOwner.downloads;
        await androidOwner.initialize();
      } else {
        try {
          desktopDownloads = offlineDirectory == null
              ? await openOfflineManager(defaultOfflineDirectory)
              : await offlineDirectory.openAtStartup<OfflineDownloadManager>(
                  hasExistingOfflineTracks: (await database.getTracksBySource(
                    MusicSourceType.offline,
                  )).isNotEmpty,
                  reconcileCatalog: libraryController.syncOfflineTracks,
                  openManager: (directory, lease) =>
                      openOfflineManager(directory, lease),
                );
        } catch (_) {
          // A full/unavailable download directory must not prevent access to the
          // rest of the player. Never print an exception containing a local path
          // or a credential-bearing transport detail.
          desktopDownloads = null;
          debugPrint('离线存储暂不可用，其他播放器功能仍可使用');
        }
        offlineDownloads = desktopDownloads;
        cleanup.downloads = desktopDownloads?.close;
      }
      final nativeAudio = _NativePlaybackAudio(
        gateway: gateway,
        enableCompositeSettings: Platform.isWindows,
      );
      cleanup.nativeAudio = nativeAudio.closeAfterInitializationFailure;
      final nativeEngine = nativeAudio.createDeck();
      PlaybackEngine engine = nativeEngine;
      cleanup.engine = () => engine.dispose();
      final equalizer = EqualizerController(
        backend:
            nativeAudio.settings?.equalizerBackend ??
            nativeEngine.equalizerBackend,
        initialSettings: preferences.equalizer,
        saveSettings: preferences.setEqualizer,
      );
      cleanup.equalizer = equalizer.close;
      final replayGain = ReplayGainController(
        backend:
            nativeAudio.settings?.replayGainBackend ??
            nativeEngine.replayGainBackend,
        initialSettings: preferences.replayGain,
        saveSettings: preferences.setReplayGain,
      );
      cleanup.replayGain = replayGain.close;
      if (nativeAudio.settings != null) {
        // Establish the primary's shared DSP generation before the coordinator
        // can restore a playback rate or issue any play intent.
        await nativeAudio.configureDeck(nativeEngine);
      }
      await equalizer.initialize();
      await replayGain.initialize();
      final settings = nativeAudio.settings;
      if (settings != null) {
        engine = CrossfadePlaybackEngine(
          primary: nativeEngine,
          createStandby: nativeAudio.createDeck,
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
      SystemMediaSession mediaSession;
      try {
        mediaSession = await AudioServiceMediaSession.initialize();
      } catch (error, stackTrace) {
        // A missing desktop session bus must not make the library inaccessible.
        debugPrint('系统媒体控制初始化失败：$error\n$stackTrace');
        mediaSession = const UnavailableSystemMediaSession();
      }
      cleanup.mediaSession = mediaSession.dispose;
      final playbackCoordinator = PlaybackCoordinator(
        engine: engine,
        cloudGateway: gateway,
        repository: repository,
        preferences: preferences,
        mediaSession: mediaSession,
        offlineDownloads: offlineDownloads,
      );
      cleanup.playback = playbackCoordinator.close;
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
        applySettings: playbackCoordinator.setCrossfadeSettings,
      );
      cleanup.crossfade = crossfade.close;
      await crossfade.initialize();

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
        offlineDirectory: offlineDirectory,
        equalizer: equalizer,
        replayGain: replayGain,
        crossfade: crossfade,
        invalidateCloudPlaybackSources: nativeAudio.invalidateHttpSources,
        closePlaybackSettings: nativeAudio.settings?.close,
        closeOwnerConnection: androidOwner?.close,
        disposeAuthSession: androidOwner?.account.dispose,
        disposeCloudGateway: androidOwner?.gateway.dispose,
        desktopInstance: desktopInstance,
      );

      try {
        await playbackCoordinator.restoreSession();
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
          authSession.restore().catchError((Object _) {
            debugPrint('115 登录信息恢复未完成，可在设置中重试');
          }),
        );
      }

      return deps;
    } catch (_) {
      await cleanup.close();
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
  }) {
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
      closeOfflineDownloads: closeOfflineDownloads,
      onOfflineSessionChanged: onOfflineSessionChanged,
    );
  }

  Future<void> dispose() {
    final existing = _disposal;
    if (existing != null) return existing;
    final operation = _dispose();
    _disposal = operation;
    unawaited(
      operation.then<void>(
        (_) {},
        onError: (Object _, StackTrace _) {
          // Native disposal and settings unregister can be retried without
          // discarding ownership of a deck whose shutdown was unconfirmed.
          if (!_resourcesReleased) _disposal = null;
        },
      ),
    );
    return operation;
  }

  Future<void> _dispose() async {
    authSession.removeListener(_onAuthSessionChanged);
    await desktopInstance?.stopAcceptingAndDrain();
    await audioFiles.close();
    try {
      await _closeOfflineDownloads?.call();
    } catch (_) {
      // Continue releasing the player/DB even when download storage is full.
      debugPrint('离线任务收尾失败，未完成下载将在下次启动后标为可重试');
    }
    libraryController.removeListener(_refreshPlaybackMetadata);
    libraryController.dispose();
    _disposeCloudGateway?.call();
    await libraryController.close();
    Object? mediaSessionCloseError;
    StackTrace? mediaSessionCloseStack;
    try {
      await playbackCoordinator.close();
    } catch (error, stackTrace) {
      // Optional OS controls must not leave the actual player running during
      // shutdown. Preserve the failure for the owner after releasing audio.
      mediaSessionCloseError = error;
      mediaSessionCloseStack = stackTrace;
    }
    await crossfade?.close();
    await equalizer?.close();
    await replayGain?.close();
    await playbackEngine.dispose();
    // A failed native disposal deliberately retains its settings participant.
    // Closing this owner earlier would lose the health gate for a live deck.
    await closePlaybackSettings?.call();
    try {
      await offlineDirectory?.close();
    } catch (_) {
      debugPrint('离线目录锁收尾失败');
    }
    await safLibrary?.dispose();
    _disposeAuthSession?.call();
    _open115Client?.dispose();
    await closeOwnerConnection?.call();
    await database?.close();
    _resourcesReleased = true;
    await desktopInstance?.close();
    if (mediaSessionCloseError != null) {
      Error.throwWithStackTrace(
        mediaSessionCloseError,
        mediaSessionCloseStack!,
      );
    }
  }
}

/// Rollback remains active until the complete graph is returned. Every acquired
/// resource registers immediately, including those opened before native audio.
final class _InitializationCleanup {
  FutureOr<void> Function()? database;
  FutureOr<void> Function()? client;
  FutureOr<void> Function()? account;
  FutureOr<void> Function()? gateway;
  FutureOr<void> Function()? owner;
  FutureOr<void> Function()? library;
  FutureOr<void> Function()? downloads;
  FutureOr<void> Function()? offlineDirectory;
  FutureOr<void> Function()? saf;
  FutureOr<void> Function()? engine;
  FutureOr<void> Function()? nativeAudio;
  FutureOr<void> Function()? equalizer;
  FutureOr<void> Function()? replayGain;
  FutureOr<void> Function()? crossfade;
  FutureOr<void> Function()? playback;
  FutureOr<void> Function()? mediaSession;

  Future<void> close() async {
    for (final release in [
      downloads,
      library,
      playback,
      mediaSession,
      crossfade,
      equalizer,
      replayGain,
      engine,
      nativeAudio,
      offlineDirectory,
      saf,
      gateway,
      account,
      client,
      owner,
      database,
    ]) {
      if (release == null) continue;
      try {
        await Future<void>.sync(release);
      } catch (_) {
        // Preserve the startup failure while still releasing other resources.
        debugPrint('播放器初始化失败后的资源收尾未完成');
      }
    }
  }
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
    for (final deck in _players.keys.toList()) {
      try {
        await deck.dispose();
        await onDeckDisposed(deck);
      } catch (_) {
        // Do not claim retirement or unregister a native owner that failed.
        debugPrint('播放器初始化失败后的原生资源收尾未完成');
      }
    }
    if (_players.isEmpty) await settings?.close();
  }
}
