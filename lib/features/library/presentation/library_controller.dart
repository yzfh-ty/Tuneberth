import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../../core/auth/cloud115_account.dart';
import '../../../core/lifecycle/runtime_graph_lifecycle.dart';
import '../../../core/network/open115_exception.dart';
import '../../../core/storage/app_preferences.dart';
import '../data/local_audio_file_import.dart';
import '../data/local_library_scanner.dart';
import '../data/local_path_identity.dart';
import '../data/media_relink_service.dart';
import '../data/tuneberth_library_repository.dart';
import '../domain/library_merge.dart';
import '../domain/library_catalog_snapshot.dart';
import '../domain/local_folder_relocation.dart';
import '../domain/music_playlist.dart';
import '../domain/music_track.dart';
import '../domain/track_metadata_override.dart';

typedef LocalSourceRelocationPlayback = Future<void> Function(
  Set<String> affectedTrackIds,
  Future<List<MusicTrack>> Function() commit,
);

/// A durable relocation remains successful when a later mirror or playback
/// refresh needs attention. Callers must not describe that outcome as rollback.
final class LocalFolderRelocationOutcome {
  const LocalFolderRelocationOutcome(this.result, {this.warning});

  final LocalFolderRelocationResult result;
  final String? warning;
  String get message =>
      warning ?? '已重新定位 ${result.affectedTrackIds.length} 首歌曲，收藏、歌单和播放记录已保留。';
}

/// Short-lived authority for one admitted cross-component file operation.
/// It exposes only the library stages needed after a picker/SAF/playback await.
/// Retaining this object after its callback finishes grants no further writes.
final class LibraryContinuation {
  LibraryContinuation._(this._controller);

  LibraryController? _controller;

  LibraryController get _current =>
      _controller ?? (throw StateError('曲库操作的继续执行权限已结束'));

  Future<LocalAudioImportResult> importLocalFiles(List<String> paths) =>
      _current._importLocalFilesAccepted(paths);

  Future<LocalAudioImportResult> importLocalTracks(
    Iterable<MusicTrack> tracks,
  ) => _current._importLocalTracksAccepted(tracks);

  Future<LocalFolderRelocationOutcome?> relocateLocalFolder(
    String oldRoot,
    String newRoot, {
    required LocalSourceRelocationPlayback runWithPlayback,
  }) => _current._relocateLocalFolderAccepted(
    oldRoot,
    newRoot,
    runWithPlayback: runWithPlayback,
  );

  void _expire() => _controller = null;
}

/// Application state controller for the music library, favorites, playlists,
/// and cloud/local source synchronization.
class LibraryController extends ChangeNotifier {
  LibraryController({
    required this._authSession,
    this._repository,
    this._preferences,
    RuntimeGraphLifecycle? lifecycle,
  }) : _lifecycle = lifecycle ?? RuntimeGraphLifecycle.active() {
    _localFolders = List<String>.from(_preferences?.localFolders ?? const []);
    _initialLocalFolders = List<String>.unmodifiable(_localFolders);
    _cloudRootCid = _preferences?.open115RootCid ?? '0';
    _cloudRootName = _preferences?.open115RootName ?? '根目录';
    _observedSessionEpoch = _authSession.sessionEpoch;
    _authSession.addListener(_onAuthChanged);
  }

  final Cloud115Account _authSession;
  final TuneberthLibraryRepository? _repository;
  final AppPreferences? _preferences;
  final RuntimeGraphLifecycle _lifecycle;
  bool _preparedSnapshotHydrated = false;
  Future<void>? _activationInitialization;
  bool _retiring = false;
  Future<void>? _retirementDrain;

  List<MusicTrack> _rawTracks = const [];
  Map<String, TrackMetadataOverride> _metadataOverrides = const {};
  Map<String, MusicTrack> _sourceById = const {};
  int _sourceIndexRevision = -1;
  int _tracksRevision = 0;
  List<MusicTrack> _visibleTracks = const [];
  LibraryMergeStats _mergeStats = const LibraryMergeStats(
    sourceCount: 0,
    visibleCount: 0,
    duplicateCount: 0,
    localPreferredCount: 0,
    qualityPreferredCount: 0,
  );

  Set<String> _favoriteIds = {};
  int _favoritesRevision = 0;
  int _cachedFavoritesRevision = -1;
  int _cachedFavoriteTracksRevision = -1;
  List<MusicTrack> _cachedFavoriteTracks = const [];
  int _playlistProjectionRevision = -1;
  Map<String, MusicTrack> _tracksById = const {};
  final _playlistProjections = <int, (List<String>, List<MusicTrack>)>{};
  List<MusicPlaylist> _playlists = const [];
  List<String> _localFolders = [];
  late final List<String> _initialLocalFolders;
  String _cloudRootCid = '0';
  String _cloudRootName = '根目录';

  String _searchQuery = '';
  LibrarySourceFilter _sourceFilter = LibrarySourceFilter.all;
  LibrarySortOrder _sortOrder = LibrarySortOrder.title;

  bool _isLoading = false;
  bool _isScanningCloud = false;
  bool _isScanningLocal = false;
  bool _cloudScanCancelled = false;
  bool _localScanCancelled = false;
  bool _disposed = false;
  int _notificationDepth = 0;
  bool _isEnrichingCloudMetadata = false;
  late int _observedSessionEpoch;
  int _cloudMetadataGeneration = 0;
  final _acceptedOperations = <Future<void>>{};
  Future<void>? _closing;
  Future<void>? _initialization;
  Future<void>? _localSourceRestoration;
  Future<void>? _localSync;
  bool _localSyncRunning = false;
  int _localSyncRequestedCancellationEpoch = 0;
  int _localSourcesGeneration = 0;
  int _localScanCancellationEpoch = 0;
  Future<void> _localFolderWrites = Future<void>.value();
  Future<void> _latestLocalFoldersWrite = Future<void>.value();
  bool _localFoldersWriteFailed = false;
  int _reloadGeneration = 0;
  int _catalogRevision = -1;
  int _localImportCancellationEpoch = 0;
  int _activeLocalImports = 0;
  int _activeLocalRemovals = 0;
  bool _isRelocatingLocalFolder = false;
  bool _localRelocationCommitStarted = false;
  String? _localRelocationStatus;
  Future<void> _pendingCollectionEdits = Future<void>.value();
  MediaRelinkService? _mediaRelinkService;
  String? _scanStatus;
  String? _localImportStatus;
  String? _localRemovalStatus;
  String? _cloudMetadataStatus;
  String? _errorMessage;

  List<MusicTrack> get rawTracks => List<MusicTrack>.unmodifiable(_rawTracks);
  Map<String, TrackMetadataOverride> get metadataOverrides =>
      Map.unmodifiable(_metadataOverrides);
  MusicTrack? sourceTrackForId(String id) {
    if (_sourceIndexRevision != _tracksRevision) {
      _sourceById = {for (final track in _rawTracks) track.id: track};
      _sourceIndexRevision = _tracksRevision;
    }
    return _sourceById[id];
  }

  MusicTrack effectiveTrack(MusicTrack source) =>
      _metadataOverrides[source.id]?.apply(source) ?? source;
  List<MusicTrack> get effectiveTracks =>
      List.unmodifiable(_rawTracks.map(effectiveTrack));
  bool canEditMetadata(MusicTrack track) =>
      !_disposed &&
      _admissionOpen &&
      !track.isTemporary &&
      track.id.isNotEmpty &&
      track.id.length <= 512 &&
      track.fileSize > 0 &&
      track.fileSize <= TrackMetadataOverride.maximumByteSize &&
      RegExp(r'^[0-9a-fA-F]{40}$').hasMatch(track.sha1) &&
      sourceTrackForId(track.id) != null;

  Future<void> saveMetadataOverride(
    MusicTrack expectedSource,
    TrackMetadataOverride? expectedOverride,
    TrackMetadataOverride? value,
  ) => _editCollection(() async {
    if (_disposed ||
        expectedSource.isTemporary ||
        expectedSource.id.isEmpty ||
        expectedSource.id.length > 512 ||
        expectedSource.fileSize <= 0 ||
        expectedSource.fileSize > TrackMetadataOverride.maximumByteSize ||
        !RegExp(r'^[0-9a-fA-F]{40}$').hasMatch(expectedSource.sha1) ||
        sourceTrackForId(expectedSource.id) == null) {
      throw const MetadataOverrideConflict();
    }
    expectedOverride?.validate();
    value?.validate();
    if (value != null && !value.matches(expectedSource)) {
      throw const MetadataOverrideConflict();
    }
    final repo = _repository;
    if (repo != null) {
      await repo.saveMetadataOverride(expectedSource, expectedOverride, value);
      final snapshot = await repo.loadCatalogSnapshot();
      if (!_disposed && snapshot.revision >= _catalogRevision) {
        _rawTracks = snapshot.tracks;
        _metadataOverrides = snapshot.metadataOverrides;
        _catalogRevision = snapshot.revision;
        _favoriteIds = snapshot.favoriteIds;
        _favoritesRevision++;
        _playlists = snapshot.playlists;
      }
    } else {
      final current = sourceTrackForId(expectedSource.id);
      if (current == null ||
          !sameMetadataEditSource(current, expectedSource) ||
          _metadataOverrides[current.id] != expectedOverride) {
        throw const MetadataOverrideConflict();
      }
      _metadataOverrides = {..._metadataOverrides}..remove(expectedSource.id);
      if (value != null && !value.isEmpty) {
        _metadataOverrides[expectedSource.id] = value;
      }
    }
    if (!_disposed) {
      _tracksRevision++;
      _recomputeVisibleTracks();
      notifyListeners();
    }
  });
  int get tracksRevision => _tracksRevision;

  /// Last complete database snapshot accepted by this projection. Later local
  /// edits may already be visible; this remains a confirmed lower bound.
  int get catalogRevision => _catalogRevision;
  List<MusicTrack> get tracks => _visibleTracks;
  LibraryMergeStats get mergeStats => _mergeStats;
  bool get hasAnyTracks => _rawTracks.isNotEmpty;

  Set<String> get favoriteIds => Set<String>.unmodifiable(_favoriteIds);
  int get favoritesRevision => _favoritesRevision;
  List<MusicPlaylist> get playlists =>
      List<MusicPlaylist>.unmodifiable(_playlists);
  List<String> get localFolders => List<String>.unmodifiable(_localFolders);
  String get cloudRootCid => _cloudRootCid;
  String get cloudRootName => _cloudRootName;

  String get searchQuery => _searchQuery;
  LibrarySourceFilter get sourceFilter => _sourceFilter;
  LibrarySortOrder get sortOrder => _sortOrder;

  bool get isLoading => _isLoading;
  bool get isScanningCloud => _isScanningCloud;
  bool get isScanningLocal => _isScanningLocal;
  bool get isImportingLocal => _activeLocalImports > 0;
  bool get isRemovingImportedLocalTracks => _activeLocalRemovals > 0;
  bool get isRelocatingLocalFolder => _isRelocatingLocalFolder;
  bool get canCancelLocalFolderRelocation =>
      _isRelocatingLocalFolder && !_localRelocationCommitStarted;
  bool get isBusyWithLocalFiles =>
      _localSyncRunning ||
      isImportingLocal ||
      isRemovingImportedLocalTracks ||
      isRelocatingLocalFolder;

  /// Composite local operations recheck this between async stages to observe
  /// an explicit [cancelScan] or [close], even after a file import has finished.
  int get localOperationEpoch => _localImportCancellationEpoch;

  bool get isEnrichingCloudMetadata => _isEnrichingCloudMetadata;
  bool get isScanning =>
      _isScanningCloud ||
      _isScanningLocal ||
      isImportingLocal ||
      isRemovingImportedLocalTracks ||
      isRelocatingLocalFolder ||
      _isEnrichingCloudMetadata;
  String? get scanStatus =>
      _localRelocationStatus ??
      _scanStatus ??
      _localImportStatus ??
      _localRemovalStatus ??
      _cloudMetadataStatus;
  String? get errorMessage => _errorMessage;

  List<MusicTrack> get favoriteTracks {
    if (_cachedFavoriteTracksRevision == _tracksRevision &&
        _cachedFavoritesRevision == _favoritesRevision) {
      return _cachedFavoriteTracks;
    }
    final favorites = [
      for (final track in _rawTracks)
        if (_favoriteIds.contains(track.id)) track,
    ];
    _cachedFavoriteTracks = List.unmodifiable(
      LibraryMerge.merge(
        favorites,
        metadataOverrides: _metadataOverrides,
      ).tracks,
    );
    _cachedFavoriteTracksRevision = _tracksRevision;
    _cachedFavoritesRevision = _favoritesRevision;
    return _cachedFavoriteTracks;
  }

  bool isFavorite(String trackId) => _favoriteIds.contains(trackId);

  List<MusicTrack> get restoredTracks =>
      List.unmodifiable(_rawTracks.where((track) => track.needsRelink));

  List<MusicTrack> matchingMediaRelinkCandidates(MusicTrack missingTrack) {
    if (!missingTrack.needsRelink ||
        missingTrack.fileSize <= 0 ||
        !RegExp(r'^[0-9a-fA-F]{40}$').hasMatch(missingTrack.sha1)) {
      return const [];
    }
    return List.unmodifiable(
      _rawTracks.where(
        (track) =>
            track.id != missingTrack.id &&
            !track.needsRelink &&
            !track.isTemporary &&
            (track.sourceType == MusicSourceType.local ||
                track.sourceType == MusicSourceType.cloud115 ||
                (track.sourceType == MusicSourceType.offline &&
                    (_mediaRelinkService?.isTargetAvailable(track) ??
                        false))) &&
            track.fileSize == missingTrack.fileSize &&
            track.sha1.toLowerCase() == missingTrack.sha1.toLowerCase(),
      ),
    );
  }

  /// Installed once by the owning runtime after it creates its verifier.
  void installMediaRelinkService(MediaRelinkService service) {
    if (_mediaRelinkService != null &&
        !identical(_mediaRelinkService, service)) {
      throw StateError('曲库已安装其他媒体重新关联服务');
    }
    _mediaRelinkService = service;
  }

  Future<MediaRelinkPreview> prepareMediaRelink(
    MusicTrack missingTrack,
    MusicTrack selectedTarget,
  ) {
    _requireAdmission();
    final service = _mediaRelinkService;
    if (_disposed || service == null) {
      return Future.error(const MediaRelinkException('媒体重新关联暂不可用，请重启应用后重试'));
    }
    return _trackAcceptedOperation(
      () => service.prepare(
        missingTrack,
        selectedTarget,
        isCancelled: () => _disposed || !_admissionOpen,
      ),
    );
  }

  Future<void> commitMediaRelink(MediaRelinkPreview preview) {
    _requireAdmission();
    final service = _mediaRelinkService;
    if (_disposed || service == null) {
      return Future.error(const MediaRelinkException('媒体重新关联暂不可用，请重启应用后重试'));
    }
    return _trackAcceptedOperation(() async {
      await service.commit(
        preview,
        isCancelled: () => _disposed || !_admissionOpen,
      );
      try {
        await _preferences?.remapTrackIdentities({
          preview.missingTrack.id: preview.selectedTarget.id,
        });
      } catch (_) {
        if (!_disposed) {
          _errorMessage = '歌曲来源已恢复；播放队列保存未能确认，请刷新后重试';
          notifyListeners();
        }
      }
      await _reloadFromDatabase();
    });
  }

  Future<void> cancelMediaRelink(MediaRelinkPreview preview) async {
    await _mediaRelinkService?.cancel(preview);
  }

  bool get _admissionOpen => !_retiring && _lifecycle.isActive;

  void _requireAdmission() {
    _lifecycle.requireActive();
    if (_retiring) throw StateError('曲库运行图正在关闭');
  }

  /// Admits the entire asynchronous pipeline before its first external await.
  /// Its explicit continuation can complete library stages while the host is
  /// retiring this graph, and the retirement drain owns the entire callback.
  Future<T> withAcceptedContinuation<T>(
    Future<T> Function(LibraryContinuation continuation) work,
  ) {
    _requireAdmission();
    if (_disposed) return Future.error(StateError('曲库已关闭'));
    return _trackAcceptedOperation(() async {
      final continuation = LibraryContinuation._(this);
      try {
        return await work(continuation);
      } finally {
        continuation._expire();
      }
    });
  }

  /// Permanently closes this graph's public and automatic work admission.
  /// Already accepted edits/imports retain their private continuation paths;
  /// stopping the graph must not turn their committed results into failures.
  /// The shared lifecycle may have been retired by the host just beforehand.
  void beginRetirement() {
    if (_retiring) return;
    _retiring = true;
    _cloudScanCancelled = true;
    _localScanCancelled = true;
    _localScanCancellationEpoch++;
    _authSession.removeListener(_onAuthChanged);
    _cancelCloudMetadata();
  }

  /// Settles accepted database/preferences work before a restore may merge.
  /// This does not dispose the projection: the host still owns its final
  /// ordered shutdown, and may retry that exact resource cleanup on failure.
  Future<void> drainForRetirement() {
    final existing = _retirementDrain;
    if (existing != null) return existing;
    final completion = Completer<void>();
    _retirementDrain = completion.future;
    // Register the shared result before cancellation callbacks can reenter.
    beginRetirement();
    unawaited(
      _drainAcceptedOperations().then(
        completion.complete,
        onError: completion.completeError,
      ),
    );
    return completion.future;
  }

  /// Installs a pure SQLite projection while ordinary graph writers remain
  /// unavailable. In particular, this must not use repository reads: those
  /// register cloud identities with the account owner as a side effect.
  /// Null local roots remain uninitialized in SQLite; normal activation will
  /// import the original preference fallback and repair its mirror later.
  void hydratePreparedSnapshot({
    required LibraryCatalogSnapshot catalog,
    required LocalLibrarySnapshot local,
  }) {
    if (_disposed ||
        !_lifecycle.isPrepared ||
        _retiring ||
        _preparedSnapshotHydrated ||
        _initialization != null ||
        _localSourceRestoration != null ||
        _acceptedOperations.isNotEmpty ||
        catalog.revision < 0 ||
        local.revision < 0) {
      throw StateError('曲库准备快照无法安装');
    }
    _preparedSnapshotHydrated = true;
    _rawTracks = catalog.tracks;
    _metadataOverrides = catalog.metadataOverrides;
    _catalogRevision = catalog.revision;
    _tracksRevision++;
    _favoriteIds = catalog.favoriteIds;
    _favoritesRevision++;
    _playlists = catalog.playlists;
    _localFolders = List<String>.of(local.roots ?? _initialLocalFolders);
    _recomputeVisibleTracks();
  }

  /// Download snapshots live in a separate source. Reconcile them before the
  /// download becomes interactive, so favorites/history always have a DB row.
  Future<void> syncOfflineTracks(List<MusicTrack> tracks) {
    _requireAdmission();
    if (_disposed) return Future.value();
    return _trackAcceptedOperation(() => _syncOfflineTracks(tracks));
  }

  Future<void> _syncOfflineTracks(List<MusicTrack> tracks) async {
    if (_disposed) return;
    if (tracks.any((track) => !track.isOffline)) {
      throw ArgumentError('离线目录只能包含已下载的本机副本');
    }
    final repo = _repository;
    if (repo != null) {
      await repo.syncOfflineTracks(tracks);
      if (_disposed) return;
      await _reloadFromDatabase();
    } else {
      _rawTracks = [
        for (final track in _rawTracks)
          if (!track.isOffline) track,
        ...tracks,
      ];
      _tracksRevision++;
      _recomputeVisibleTracks();
    }
    notifyListeners();
  }

  /// The remote download owner has already committed the catalog. Only read
  /// it here; replaying a UI download snapshot could delete real associations.
  Future<void> reloadCatalog({required int minimumRevision}) {
    _requireAdmission();
    if (minimumRevision < 0) {
      return Future.error(ArgumentError.value(minimumRevision));
    }
    if (_disposed) {
      return Future.error(const LibraryCatalogUnavailableException());
    }
    return _trackLocalTask(() async {
      if (_disposed || _repository == null) {
        throw const LibraryCatalogUnavailableException();
      }
      final published = await _reloadFromDatabase(
        minimumRevision: minimumRevision,
      );
      if (_disposed || _catalogRevision < minimumRevision) {
        // A superseding read may fail. Generation invalidation alone is never
        // evidence that the acknowledged commit reached the UI.
        throw const LibraryCatalogUnavailableException();
      }
      if (published) notifyListeners();
    });
  }

  void _requireActivation() {
    if (_lifecycle.phase != RuntimeGraphPhase.activating ||
        !_preparedSnapshotHydrated ||
        _retiring ||
        _disposed) {
      throw StateError('曲库只能在候选运行图激活期间接入');
    }
  }

  /// A host-only projection acknowledgement after exact maintenance release.
  /// The injected reader is a pure database snapshot, unlike the repository's
  /// ordinary load path which also registers cloud identities with the Owner.
  /// Public library commands remain unavailable throughout this operation.
  Future<void> reloadCatalogForActivation({
    required int minimumRevision,
    required Future<LibraryCatalogSnapshot> Function() readCatalog,
  }) {
    _requireActivation();
    if (minimumRevision < 0) {
      return Future.error(ArgumentError.value(minimumRevision));
    }
    return _trackLocalTask(() async {
      _requireActivation();
      final snapshot = await readCatalog();
      _requireActivation();
      if (snapshot.revision < minimumRevision || snapshot.revision < 0) {
        throw const LibraryCatalogUnavailableException();
      }
      // Concurrent Owner acknowledgements can finish in reverse order. A
      // newer installed projection confirms an older minimum without rollback.
      if (snapshot.revision >= _catalogRevision) {
        _rawTracks = snapshot.tracks;
        _metadataOverrides = snapshot.metadataOverrides;
        _catalogRevision = snapshot.revision;
        _tracksRevision++;
        _favoriteIds = snapshot.favoriteIds;
        _favoritesRevision++;
        _playlists = snapshot.playlists;
        _recomputeVisibleTracks();
        notifyListeners();
      }
      if (_catalogRevision < minimumRevision) {
        throw const LibraryCatalogUnavailableException();
      }
    });
  }

  /// Strict deferred roots/mirror initialization for an unpublished candidate.
  /// Failure keeps ordinary commands closed and permits an explicit retry on
  /// this same controller. No scan, metadata worker or cloud registration runs.
  Future<void> initializeForActivation({
    required Future<LibraryCatalogSnapshot> Function() readCatalog,
  }) {
    _requireActivation();
    final existing = _activationInitialization;
    if (existing != null) return existing;
    final completion = Completer<void>();
    _activationInitialization = completion.future;
    completion.future.ignore();
    unawaited(
      _trackLocalTask(() async {
        _requireActivation();
        final repo = _repository;
        if (repo == null) throw const LibraryCatalogUnavailableException();
        _isLoading = true;
        notifyListeners();
        try {
          _requireActivation();
          final roots = await repo.initializeLocalSources(_initialLocalFolders);
          _requireActivation();
          final prefs = _preferences;
          if (prefs != null) {
            // Reload first: an earlier lost ACK may have committed its mirror.
            // Confirm before deciding whether another assignment is needed.
            await prefs.withExportSnapshot((_) async {});
            _requireActivation();
            if (!listEquals(prefs.localFolders, roots)) {
              await prefs.setLocalFolders(roots);
              _requireActivation();
            }
          }
          _localFolders = List<String>.of(roots);
          await reloadCatalogForActivation(
            minimumRevision: _catalogRevision,
            readCatalog: readCatalog,
          );
          _requireActivation();
          // Normal post-publication initialization need not replay bootstrap.
          _localSourceRestoration = Future.value();
          _initialization = Future.value();
          _errorMessage = null;
        } finally {
          _isLoading = false;
          notifyListeners();
        }
      }).then(
        completion.complete,
        onError: (Object error, StackTrace stack) {
          if (identical(_activationInitialization, completion.future)) {
            _activationInitialization = null;
          }
          completion.completeError(error, stack);
        },
      ),
    );
    return completion.future;
  }

  List<MusicTrack> tracksForPlaylist(MusicPlaylist playlist) {
    if (_playlistProjectionRevision != _tracksRevision) {
      _tracksById = {
        for (final track in _rawTracks) track.id: effectiveTrack(track),
      };
      _playlistProjectionRevision = _tracksRevision;
      _playlistProjections.clear();
    }
    if (playlist.trackIds.isEmpty) {
      _playlistProjections.remove(playlist.id);
      return const [];
    }
    final cached = _playlistProjections[playlist.id];
    if (cached != null && identical(cached.$1, playlist.trackIds)) {
      return cached.$2;
    }
    final tracks = List<MusicTrack>.unmodifiable([
      for (final id in playlist.trackIds)
        if (_tracksById.containsKey(id)) _tracksById[id]!,
    ]);
    _playlistProjections[playlist.id] = (playlist.trackIds, tracks);
    return tracks;
  }

  /// Loads cached tracks, favorites, and playlists from SQLite.
  Future<void> initialize() {
    _requireAdmission();
    return _initializeOnce();
  }

  Future<void> _initializeOnce() {
    final existing = _initialization;
    if (existing != null) return existing;
    if (_disposed) return Future.value();
    final completion = Completer<void>();
    _initialization = completion.future;
    unawaited(
      _trackAcceptedOperation(() => Future<void>.sync(_initialize))
          .then(completion.complete, onError: completion.completeError),
    );
    return completion.future;
  }

  Future<void> _initialize() async {
    final repo = _repository;
    if (_disposed || repo == null) return;
    _isLoading = true;
    notifyListeners();
    try {
      await _ensureLocalSources();
      await _reloadFromDatabase();
    } catch (error) {
      _errorMessage = '读取本地曲库失败：$error';
    } finally {
      _isLoading = false;
      notifyListeners();
    }
    if (!_disposed && _admissionOpen && _authSession.isConnected) {
      unawaited(enrichCloudMetadata());
    }
  }

  /// Hydrates DB-authoritative roots before session restore or the first scan.
  /// Old preferences are imported only once; afterward they are a mirror.
  Future<void> restoreLocalSources() {
    _requireAdmission();
    return _ensureLocalSources();
  }

  Future<void> _ensureLocalSources() {
    final existing = _localSourceRestoration;
    if (existing != null) return existing;
    if (_disposed) return Future.value();
    return _localSourceRestoration = _trackLocalTask(_restoreLocalSources);
  }

  Future<void> _restoreLocalSources() async {
    final repo = _repository;
    if (_disposed || repo == null) return;
    final roots = await repo.initializeLocalSources(_initialLocalFolders);
    // An already accepted add/remove owns its desired snapshot. Its serialized
    // writer awaits this bootstrap and will save that newer snapshot itself.
    if (_disposed || _localSourcesGeneration != 0) return;
    final changed = !listEquals(_localFolders, roots);
    _localFolders = List<String>.of(roots);
    if (!listEquals(_preferences?.localFolders, roots)) {
      try {
        await _preferences?.setLocalFolders(roots);
      } catch (_) {
        if (!_disposed && _localSourcesGeneration == 0) {
          _errorMessage = '已恢复数据库中的音乐来源，但设置镜像未能保存；下次启动会再次修复。';
        }
      }
    }
    if (!_disposed && _localSourcesGeneration == 0 && changed) {
      notifyListeners();
    }
  }

  void setSearchQuery(String query) {
    _requireAdmission();
    if (_disposed || query == _searchQuery) return;
    _searchQuery = query;
    _recomputeVisibleTracks();
    notifyListeners();
  }

  void setSourceFilter(LibrarySourceFilter filter) {
    _requireAdmission();
    if (_disposed || filter == _sourceFilter) return;
    _sourceFilter = filter;
    _recomputeVisibleTracks();
    notifyListeners();
  }

  void setSortOrder(LibrarySortOrder order) {
    _requireAdmission();
    if (_disposed || order == _sortOrder) return;
    _sortOrder = order;
    _recomputeVisibleTracks();
    notifyListeners();
  }

  void cancelScan() {
    _requireAdmission();
    if (_disposed) return;
    if (_isScanningCloud) _cloudScanCancelled = true;
    if (_localSyncRunning) {
      _localScanCancelled = true;
      _localScanCancellationEpoch++;
    }
    _localImportCancellationEpoch++;
    _cancelCloudMetadata();
    notifyListeners();
  }

  Future<void> setCloudRoot({required String cid, required String name}) {
    _requireAdmission();
    if (_disposed) return Future.value();
    return _trackAcceptedOperation(() => _setCloudRoot(cid: cid, name: name));
  }

  Future<void> _setCloudRoot({
    required String cid,
    required String name,
  }) async {
    _cloudScanCancelled = true;
    _cancelCloudMetadata();
    _cloudRootCid = cid.trim().isEmpty ? '0' : cid.trim();
    _cloudRootName = name.trim().isEmpty ? '根目录' : name.trim();
    await _preferences?.setOpen115Root(
      cid: _cloudRootCid,
      name: _cloudRootName,
    );
    notifyListeners();
  }

  Future<void> syncCloud() {
    _requireAdmission();
    if (_disposed) return Future.value();
    return _trackAcceptedOperation(_syncCloud);
  }

  Future<void> _syncCloud() async {
    final repo = _repository;
    if (_disposed ||
        repo == null ||
        !_authSession.isConnected ||
        _isScanningCloud) {
      return;
    }

    _cancelCloudMetadata();
    final sessionEpoch = _authSession.sessionEpoch;
    bool cancelled() =>
        _disposed ||
        _cloudScanCancelled ||
        !_admissionOpen ||
        sessionEpoch != _authSession.sessionEpoch;
    var synchronized = false;
    _isScanningCloud = true;
    _cloudScanCancelled = false;
    _errorMessage = null;
    _scanStatus = '正在扫描 115 网盘（$_cloudRootName）…';
    notifyListeners();

    try {
      await repo.syncCloudDirectory(
        _cloudRootCid,
        onProgress: (folders, tracks) {
          if (cancelled()) return;
          _scanStatus = '正在扫描 115 网盘：已扫描 $folders 个目录，发现 $tracks 首歌曲';
          notifyListeners();
        },
        isCancelled: cancelled,
      );
      if (cancelled()) {
        _scanStatus = null;
        return;
      }
      await _reloadFromDatabase();
      synchronized = !cancelled();
      _scanStatus = null;
    } on Open115Exception catch (error) {
      if (error.kind != Open115ErrorKind.cancelled) {
        _errorMessage = '115 云端同步失败：${error.message}';
      }
      _scanStatus = null;
    } catch (error) {
      _errorMessage = '115 云端同步失败：$error';
      _scanStatus = null;
    } finally {
      _isScanningCloud = false;
      notifyListeners();
    }
    if (synchronized && _admissionOpen) unawaited(enrichCloudMetadata());
  }

  Future<void> clearCloudData() {
    _requireAdmission();
    if (_disposed) return Future.value();
    return _trackAcceptedOperation(_clearCloudData);
  }

  Future<void> _clearCloudData() async {
    _cloudScanCancelled = true;
    _cancelCloudMetadata();
    await _repository?.clearCloudTracks();
    await _reloadFromDatabase();
    notifyListeners();
  }

  /// Optional background work; a completed directory snapshot remains visible
  /// immediately. Calling this again replaces the previous enrichment task.
  Future<void> enrichCloudMetadata() {
    _requireAdmission();
    final repo = _repository;
    if (_disposed ||
        repo == null ||
        !_authSession.isConnected ||
        _isLoading ||
        _isScanningCloud) {
      return Future.value();
    }
    _cancelCloudMetadata();
    final generation = _cloudMetadataGeneration;
    final sessionEpoch = _authSession.sessionEpoch;
    return _trackAcceptedOperation(
      () => _enrichCloudMetadata(repo, generation, sessionEpoch),
    );
  }

  Future<void> _enrichCloudMetadata(
    TuneberthLibraryRepository repo,
    int generation,
    int sessionEpoch,
  ) async {
    bool cancelled() =>
        _disposed ||
        !_admissionOpen ||
        generation != _cloudMetadataGeneration ||
        sessionEpoch != _authSession.sessionEpoch ||
        !_authSession.isConnected;
    _isEnrichingCloudMetadata = true;
    _cloudMetadataStatus = '正在读取云端歌曲标签…';
    notifyListeners();
    try {
      await repo.enrichCloudMetadata(
        isCancelled: cancelled,
        onTrackUpdated: (updated) {
          if (cancelled()) return;
          _rawTracks = [
            for (final track in _rawTracks)
              track.id == updated.id ? updated : track,
          ];
          _tracksRevision++;
          _recomputeVisibleTracks();
        },
        onProgress: (completed, total) {
          if (cancelled()) return;
          _cloudMetadataStatus = '正在读取云端歌曲标签：$completed / $total';
          notifyListeners();
        },
      );
    } catch (_) {
      // Metadata is optional; raw exceptions may contain a signed source URL.
    } finally {
      if (generation == _cloudMetadataGeneration) {
        _isEnrichingCloudMetadata = false;
        _cloudMetadataStatus = null;
        notifyListeners();
      }
    }
  }

  void _cancelCloudMetadata() {
    _cloudMetadataGeneration++;
    _repository?.cancelCloudMetadata();
    _isEnrichingCloudMetadata = false;
    _cloudMetadataStatus = null;
  }

  void _onAuthChanged() {
    if (_disposed || !_admissionOpen) return;
    if (_observedSessionEpoch != _authSession.sessionEpoch) {
      _observedSessionEpoch = _authSession.sessionEpoch;
      _cloudScanCancelled = true;
      _cancelCloudMetadata();
      notifyListeners();
    }
    if (_admissionOpen &&
        _authSession.isConnected &&
        !_isEnrichingCloudMetadata) {
      unawaited(enrichCloudMetadata());
    }
  }

  @override
  void notifyListeners() {
    if (_disposed) return;
    _notificationDepth++;
    try {
      super.notifyListeners();
    } finally {
      _notificationDepth--;
      if (_disposed && _notificationDepth == 0) super.dispose();
    }
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _cloudScanCancelled = true;
    _localScanCancelled = true;
    _localImportCancellationEpoch++;
    _cancelCloudMetadata();
    _authSession.removeListener(_onAuthChanged);
    // Revoke work synchronously, but ChangeNotifier cannot be disposed while
    // its (possibly nested) notification stack is still visiting listeners.
    if (_notificationDepth == 0) super.dispose();
  }

  /// Revokes new work synchronously, then drains every accepted operation
  /// before its database/preferences dependencies can be closed or restored.
  /// This is final shutdown, not a resumable maintenance or relocation gate.
  Future<void> close() {
    final existing = _closing;
    if (existing != null) return existing;
    final completion = Completer<void>();
    _closing = completion.future;
    dispose();
    unawaited(() async {
      try {
        await _mediaRelinkService?.close();
        await _drainAcceptedOperations();
        completion.complete();
      } catch (error, stack) {
        completion.completeError(error, stack);
      }
    }());
    return completion.future;
  }

  Future<void> _drainAcceptedOperations() async {
    // An accepted operation can append work while its awaited callback is
    // finishing. A single snapshot would miss that work, so drain to empty.
    while (_acceptedOperations.isNotEmpty) {
      await Future.wait(List<Future<void>>.of(_acceptedOperations));
    }
  }

  Future<T> _trackAcceptedOperation<T>(Future<T> Function() operation) {
    // Public callers have already checked admission. Private stages are
    // covered by an existing lease or its explicit continuation, so a shared
    // lifecycle retirement between awaits must not revoke that accepted work.
    // Install a lease before invoking code that may synchronously notify a
    // listener and reenter close(). Return the original command Future so
    // shared initialization/scan commands retain their identity and errors.
    final completion = Completer<void>();
    _acceptedOperations.add(completion.future);
    void release() {
      _acceptedOperations.remove(completion.future);
      completion.complete();
    }

    try {
      final task = operation();
      unawaited(
        task.then<void>(
          (_) => release(),
          onError: (Object _, StackTrace _) {
            release();
          },
        ),
      );
      return task;
    } catch (error, stack) {
      release();
      return Future<T>.error(error, stack);
    }
  }

  /// Imports and persists an explicit file selection before returning tracks
  /// for playback. Initialization only waits for cached SQLite state.
  Future<LocalAudioImportResult> importLocalFiles(List<String> paths) {
    _requireAdmission();
    return _importLocalFilesAccepted(paths);
  }

  Future<LocalAudioImportResult> _importLocalFilesAccepted(List<String> paths) {
    final selected = List<String>.of(paths);
    if (_disposed) {
      return Future.value(
        LocalAudioImportResult(cancelledCount: selected.length),
      );
    }
    return _trackLocalTask(
      () => _importLocal(
        selected.length,
        (repo, cancelled) =>
            repo.importLocalFiles(selected, isCancelled: cancelled),
      ),
    );
  }

  /// Use only for platform documents with verified persistent read access.
  /// Temporary documents can be played directly, but are not durable imports.
  Future<LocalAudioImportResult> importLocalTracks(
    Iterable<MusicTrack> tracks,
  ) {
    _requireAdmission();
    return _importLocalTracksAccepted(tracks);
  }

  Future<LocalAudioImportResult> _importLocalTracksAccepted(
    Iterable<MusicTrack> tracks,
  ) {
    final selected = List<MusicTrack>.of(tracks);
    if (_disposed) {
      return Future.value(
        LocalAudioImportResult(cancelledCount: selected.length),
      );
    }
    if (selected.any(
      (track) => track.sourceType != MusicSourceType.local || track.isTemporary,
    )) {
      return Future<LocalAudioImportResult>.error(
        ArgumentError('单文件导入只能包含有持久读取权限的本地音频'),
      );
    }
    return _trackLocalTask(
      () => _importLocal(
        selected.length,
        (repo, cancelled) =>
            repo.importLocalTracks(selected, isCancelled: cancelled),
      ),
    );
  }

  /// Removes only committed standalone imports from the library index.
  /// Physical files and platform document permissions remain untouched.
  Future<Set<String>> removeImportedLocalTracks(Iterable<String> ids) {
    _requireAdmission();
    if (_disposed) return Future.value(const <String>{});
    final selected = Set<String>.of(ids);
    return _trackLocalTask(() => _removeImportedLocalTracks(selected));
  }

  Future<Set<String>> _removeImportedLocalTracks(Set<String> selected) async {
    if (_disposed || selected.isEmpty) return const <String>{};
    final repo = _repository;
    if (repo == null) {
      _errorMessage = '此会话无法移除本地导入，请重新打开曲库后重试';
      notifyListeners();
      throw StateError('此会话无法移除本地导入，请重新打开曲库后重试');
    }
    final epoch = _localImportCancellationEpoch;
    bool cancelled() => _disposed || epoch != _localImportCancellationEpoch;
    _activeLocalRemovals++;
    _errorMessage = null;
    _localRemovalStatus = '正在移除本地导入…';
    notifyListeners();
    Set<String>? removed;
    try {
      await _initializeOnce();
      if (cancelled()) return const <String>{};
      _errorMessage = null;
      removed = Set<String>.unmodifiable(
        await repo.removeImportedLocalTracks(selected, isCancelled: cancelled),
      );
      if (!_disposed && removed.isNotEmpty) await _reloadFromDatabase();
      return removed;
    } catch (_) {
      if (removed != null) {
        // A committed removal must still be reported if its projection fails
        // or cancellation arrives after the transaction's commit boundary.
        if (!_disposed) {
          _errorMessage = '本地导入已移除，但曲库刷新失败，请重新打开曲库';
        }
        return removed;
      }
      if (!_disposed) _errorMessage = '移除本地导入失败，请重试';
      throw StateError('移除本地导入失败，请重试');
    } finally {
      _activeLocalRemovals--;
      if (_activeLocalRemovals == 0) _localRemovalStatus = null;
      notifyListeners();
    }
  }

  Future<LocalAudioImportResult> _importLocal(
    int selectedCount,
    Future<LocalAudioImportResult> Function(
      TuneberthLibraryRepository,
      bool Function(),
    )
    import,
  ) async {
    if (_disposed) {
      return LocalAudioImportResult(cancelledCount: selectedCount);
    }
    final repo = _repository;
    if (repo == null) return LocalAudioImportResult(errorCount: selectedCount);
    final epoch = _localImportCancellationEpoch;
    bool cancelled() => _disposed || epoch != _localImportCancellationEpoch;
    _activeLocalImports++;
    _errorMessage = null;
    _localImportStatus = '正在导入选中的本地音频…';
    notifyListeners();
    LocalAudioImportResult? imported;
    try {
      // createLive may already be initializing in the background. Reuse that
      // same read so an older startup snapshot cannot replace imported rows.
      await _initializeOnce();
      if (cancelled()) {
        return LocalAudioImportResult(cancelledCount: selectedCount);
      }
      _errorMessage = null;
      final result = await import(repo, cancelled);
      imported = result;
      if (!_disposed && result.tracks.isNotEmpty) {
        await _reloadFromDatabase();
      }
      if (!_disposed && result.failedCount > 0) _errorMessage = result.message;
      return result;
    } catch (_) {
      // A projection read can fail after the import committed. Preserve the
      // truthful persisted result, so callers can still play its saved tracks.
      if (imported != null) {
        if (!_disposed) _errorMessage = '音频已保存，但曲库刷新失败，请重新打开曲库';
        return imported;
      }
      final result = LocalAudioImportResult(errorCount: selectedCount);
      if (!_disposed) _errorMessage = result.message;
      return result;
    } finally {
      _activeLocalImports--;
      if (_activeLocalImports == 0) _localImportStatus = null;
      notifyListeners();
    }
  }

  Future<T> _trackLocalTask<T>(Future<T> Function() operation) {
    return _trackAcceptedOperation(() => Future<T>.microtask(operation));
  }

  /// Rebinds an existing root without moving files or replacing song IDs.
  /// Expensive verification precedes the short playback transaction barrier.
  Future<LocalFolderRelocationOutcome?> relocateLocalFolder(
    String oldRoot,
    String newRoot, {
    required LocalSourceRelocationPlayback runWithPlayback,
  }) {
    _requireAdmission();
    return _relocateLocalFolderAccepted(
      oldRoot,
      newRoot,
      runWithPlayback: runWithPlayback,
    );
  }

  Future<LocalFolderRelocationOutcome?> _relocateLocalFolderAccepted(
    String oldRoot,
    String newRoot, {
    required LocalSourceRelocationPlayback runWithPlayback,
  }) {
    if (_disposed) return Future.value();
    if (_repository == null) {
      return Future.error(
        const LocalFolderRelocationException('此会话无法重新定位音乐文件夹'),
      );
    }
    if (isBusyWithLocalFiles) {
      return Future.error(
        const LocalFolderRelocationException('本地文件操作尚未完成，请稍后重试'),
      );
    }
    final cancellationEpoch = _localImportCancellationEpoch;
    final sourceGeneration = _localSourcesGeneration;
    _isRelocatingLocalFolder = true;
    return _trackLocalTask(() async {
      final repo = _repository;
      bool cancelled() =>
          _disposed ||
          cancellationEpoch != _localImportCancellationEpoch ||
          sourceGeneration != _localSourcesGeneration;
      LocalFolderRelocationResult? committed;
      final warnings = <String>[];
      _errorMessage = null;
      _localRelocationStatus = '正在核对音乐文件夹的新位置…';
      notifyListeners();
      try {
        await _initializeOnce();
        await _latestLocalFoldersWrite;
        if (cancelled()) return null;
        final plan = await repo.prepareLocalFolderRelocation(
          oldRoot,
          newRoot,
          isCancelled: cancelled,
          onProgress: (checked, total) {
            if (cancelled()) return;
            _localRelocationStatus = '正在核对音乐文件夹：$checked / $total 首';
            notifyListeners();
          },
        );
        if (cancelled()) return null;
        _localRelocationStatus = '正在复核音乐文件夹的新位置…';
        notifyListeners();
        try {
          committed = await repo.commitLocalFolderRelocation(
            plan,
            isCancelled: cancelled,
            runWithCommit: (write) async {
              if (cancelled()) {
                throw const LocalFolderRelocationException(
                  '已取消重新定位，原有音乐来源已保留',
                  isCancelled: true,
                );
              }
              _localRelocationCommitStarted = true;
              _localRelocationStatus = '正在更新音乐文件夹位置…';
              notifyListeners();
              LocalFolderRelocationResult? durable;
              try {
                await runWithPlayback(plan.affectedTrackIds, () async {
                  durable = await write();
                  committed = durable;
                  return durable!.tracks;
                });
              } catch (_) {
                if (durable == null) rethrow;
                warnings.add('当前播放恢复未完成，请重新选择歌曲或重试播放。');
              }
              return durable ??
                  (throw const LocalFolderRelocationException('音乐文件夹未能更新，请重试'));
            },
          );
        } catch (_) {
          if (committed == null) rethrow;
          warnings.add('更新后的状态确认未完成，请重新打开曲库。');
        }
        final result = committed;
        if (result == null) {
          throw const LocalFolderRelocationException('音乐文件夹未能更新，请重试');
        }
        // The DB now owns this result even if cancellation/close arrived after
        // its commit boundary. Do not claim rollback or restore old roots.
        _localFolders = List<String>.of(result.roots);
        _localSourcesGeneration++;
        _reloadGeneration++;
        try {
          await _preferences?.setLocalFolders(result.roots);
          _localFoldersWriteFailed = false;
        } catch (_) {
          // Retrying a source write would scan a possibly stale snapshot.
          // Startup instead reads the authoritative DB and repairs the mirror.
          warnings.add('设置镜像未能保存，下次启动会按数据库中的新位置修复。');
        }
        if (!_disposed) {
          try {
            await _reloadFromDatabase();
          } catch (_) {
            warnings.add('曲库刷新未完成，请重新打开曲库。');
          }
        }
        final warning = warnings.isEmpty ? null : '目录已更新，${warnings.join()}';
        if (!_disposed) _errorMessage = warning;
        return LocalFolderRelocationOutcome(result, warning: warning);
      } on LocalFolderRelocationException catch (error) {
        if (error.isCancelled || cancelled()) return null;
        if (!_disposed) _errorMessage = error.message;
        rethrow;
      } catch (_) {
        if (committed == null && cancelled()) return null;
        const message = '未能重新定位音乐文件夹，原有来源和关联已保留，请检查文件后重试。';
        if (!_disposed) _errorMessage = message;
        throw const LocalFolderRelocationException(message);
      } finally {
        _isRelocatingLocalFolder = false;
        _localRelocationCommitStarted = false;
        _localRelocationStatus = null;
        notifyListeners();
      }
    });
  }

  Future<void> addLocalFolder(String folderPath) {
    _requireAdmission();
    if (_disposed) return Future<void>.value();
    if (_isRelocatingLocalFolder) {
      return Future.error(StateError('音乐文件夹正在重新定位，请稍后重试'));
    }
    final trimmed = folderPath.trim();
    if (trimmed.isEmpty) return Future<void>.value();
    if (_localFolders.any(
      (folder) => LocalPathIdentity.samePath(folder, trimmed),
    )) {
      if (_localFoldersWriteFailed) return _changeLocalFolders(_localFolders);
      return Future<void>.value();
    }
    return _changeLocalFolders([..._localFolders, trimmed]);
  }

  Future<void> removeLocalFolder(String folderPath) {
    _requireAdmission();
    if (_disposed) return Future<void>.value();
    if (_isRelocatingLocalFolder) {
      return Future.error(StateError('音乐文件夹正在重新定位，请稍后重试'));
    }
    return _changeLocalFolders([
      for (final folder in _localFolders)
        if (!LocalPathIdentity.samePath(folder, folderPath.trim())) folder,
    ]);
  }

  Future<void> _changeLocalFolders(List<String> folders) {
    final snapshot = List<String>.unmodifiable(folders);
    _localFolders = snapshot;
    final generation = ++_localSourcesGeneration;
    // Revoke both an old scan's commit permission and any projection read it
    // already started before publishing the changed source configuration.
    _reloadGeneration++;
    final writing = _queueLocalFoldersWrite(snapshot, generation);
    final scanning = _startLocalSync();
    return _trackLocalTask(() async {
      notifyListeners();
      try {
        await writing;
      } catch (_) {
        if (!_disposed && generation == _localSourcesGeneration) {
          _errorMessage = '本地文件夹设置未能保存，请重试';
          notifyListeners();
        }
        throw StateError('本地文件夹设置未能保存，请重试');
      }
      await scanning;
    });
  }

  Future<void> _queueLocalFoldersWrite(List<String> snapshot, int generation) {
    _localFoldersWriteFailed = false;
    final previous = _localFolderWrites;
    final writing = _trackLocalTask(() async {
      await previous;
      try {
        await _ensureLocalSources();
        await _preferences?.setLocalFolders(snapshot);
        await _repository?.setLocalSources(snapshot);
      } catch (_) {
        if (generation == _localSourcesGeneration) {
          _localFoldersWriteFailed = true;
        }
        rethrow;
      }
    });
    _latestLocalFoldersWrite = writing;
    _localFolderWrites = writing.then<void>((_) {}, onError: (Object _) {});
    return writing;
  }

  Future<void> syncLocal() {
    _requireAdmission();
    return _startLocalSync();
  }

  Future<void> _startLocalSync() {
    if (!_admissionOpen) return Future.value();
    if (_disposed || _isRelocatingLocalFolder) return Future<void>.value();
    if (_localFoldersWriteFailed) {
      // Retry only on an explicit call. The worker stops after a failed write
      // rather than repeatedly saving/scanning an unacknowledged snapshot.
      final generation = ++_localSourcesGeneration;
      _reloadGeneration++;
      _queueLocalFoldersWrite(
        List<String>.unmodifiable(_localFolders),
        generation,
      );
    }
    // Capture permission before the worker's first microtask so an immediate
    // cancel revokes this request too. A later explicit request may renew it.
    _localSyncRequestedCancellationEpoch = _localScanCancellationEpoch;
    final existing = _localSync;
    if (_localSyncRunning && existing != null) return existing;
    _localSyncRunning = true;
    final task = _trackLocalTask(_syncLocalUntilStable);
    _localSync = task;
    void release() {
      if (identical(_localSync, task)) _localSync = null;
    }

    unawaited(
      task.then<void>((_) => release(), onError: (Object _) => release()),
    );
    return task;
  }

  Future<void> _syncLocalUntilStable() async {
    try {
      while (!_disposed) {
        final generation = _localSourcesGeneration;
        final cancellationEpoch = _localSyncRequestedCancellationEpoch;
        try {
          await _latestLocalFoldersWrite;
        } catch (_) {
          if (!_disposed && generation == _localSourcesGeneration) {
            _errorMessage = '本地文件夹设置未能保存，请重试';
            notifyListeners();
          }
          if (generation != _localSourcesGeneration) continue;
          return;
        }
        if (generation != _localSourcesGeneration ||
            cancellationEpoch != _localSyncRequestedCancellationEpoch) {
          continue;
        }
        if (_disposed || cancellationEpoch != _localScanCancellationEpoch) {
          return;
        }
        await _syncLocal(
          List<String>.of(_localFolders),
          generation,
          cancellationEpoch,
        );
        if (generation == _localSourcesGeneration &&
            cancellationEpoch == _localSyncRequestedCancellationEpoch) {
          return;
        }
      }
    } finally {
      _localSyncRunning = false;
    }
  }

  Future<void> _syncLocal(
    List<String> folders,
    int generation,
    int cancellationEpoch,
  ) async {
    final repo = _repository;
    if (_disposed || repo == null) return;

    bool cancelled() =>
        _disposed ||
        _localScanCancelled ||
        generation != _localSourcesGeneration ||
        cancellationEpoch != _localScanCancellationEpoch;

    _isScanningLocal = true;
    _localScanCancelled = false;
    _errorMessage = null;
    _scanStatus = '正在扫描本地音乐文件夹…';
    notifyListeners();

    try {
      await repo.syncLocalFolders(
        folders,
        onProgress: (files, tracks) {
          if (cancelled()) return;
          _scanStatus = '正在扫描本地文件夹：已检查 $files 个音频文件，索引 $tracks 首';
          notifyListeners();
        },
        isCancelled: cancelled,
      );
      if (cancelled()) {
        _scanStatus = null;
        return;
      }
      await _reloadFromDatabase();
      _scanStatus = null;
    } on LocalLibraryScanException catch (error) {
      if (!error.isCancelled && !cancelled()) {
        _errorMessage = '本地文件夹扫描失败：${error.message}';
      }
      _scanStatus = null;
    } catch (error) {
      if (!cancelled()) _errorMessage = '本地文件夹扫描失败：$error';
      _scanStatus = null;
    } finally {
      _isScanningLocal = false;
      notifyListeners();
    }
  }

  Future<void> syncAll() {
    _requireAdmission();
    if (_disposed) return Future.value();
    return _trackAcceptedOperation(_syncAll);
  }

  Future<void> _syncAll() async {
    if (_admissionOpen && _localFolders.isNotEmpty) {
      await _startLocalSync();
    }
    if (_admissionOpen && _authSession.isConnected) {
      await _syncCloud();
    }
  }

  Future<void> toggleFavorite(String trackId) => _editCollection(
    () => _setFavorites([trackId], !_favoriteIds.contains(trackId)),
  );

  Future<void> setFavorites(Iterable<String> trackIds, bool favorite) {
    final ids = trackIds.toSet();
    return _editCollection(() => _setFavorites(ids, favorite));
  }

  Future<void> _setFavorites(Iterable<String> trackIds, bool favorite) async {
    final ids = trackIds.toSet();
    if (ids.isEmpty) return;
    // Removing stale favorite identities is safe; adding requires a DB track.
    if (favorite) _requireKnownTracks(ids);
    await _repository?.setFavorites(ids, favorite);
    final updated = Set<String>.from(_favoriteIds);
    if (favorite) {
      updated.addAll(ids);
    } else {
      updated.removeAll(ids);
    }
    _favoriteIds = updated;
    _favoritesRevision++;
    notifyListeners();
  }

  Future<T> _editCollection<T>(Future<T> Function() operation) {
    _requireAdmission();
    if (_disposed) {
      return Future.error(const LibraryCatalogUnavailableException());
    }
    // Revoke reads both when accepting an edit and after its final DB await.
    // Otherwise a read begun while the write is pending could overwrite the
    // successfully edited favorite or playlist with an older snapshot.
    _reloadGeneration++;
    final result = _trackAcceptedOperation(
      () => _pendingCollectionEdits.then((_) async {
        try {
          return await operation();
        } finally {
          _reloadGeneration++;
        }
      }),
    );
    // Keep the queue usable after an operation fails; return the real error to
    // its caller so a failed write is never published as a successful edit.
    _pendingCollectionEdits = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  void _requireKnownTracks(Iterable<String> trackIds) {
    final knownIds = {for (final track in _rawTracks) track.id};
    if (!knownIds.containsAll(trackIds)) {
      throw ArgumentError('所选歌曲已不在曲库中，请刷新后重试');
    }
  }

  Future<int?> createPlaylist(String name) =>
      _editCollection(() => _createPlaylist(name));

  Future<int?> _createPlaylist(String name) async {
    final trimmed = name.trim();
    if (trimmed.isEmpty) return null;
    final repo = _repository;
    if (repo != null) {
      final id = await repo.createPlaylist(trimmed);
      _playlists = await repo.getPlaylists();
      notifyListeners();
      return id;
    }
    final now = DateTime.now();
    final nextId = _playlists.isEmpty
        ? 1
        : _playlists.map((p) => p.id).reduce((a, b) => a > b ? a : b) + 1;
    _playlists = [
      MusicPlaylist(
        id: nextId,
        name: trimmed,
        trackIds: const [],
        createdAt: now,
        updatedAt: now,
      ),
      ..._playlists,
    ];
    notifyListeners();
    return nextId;
  }

  Future<void> renamePlaylist(int playlistId, String newName) =>
      _editCollection(() => _renamePlaylist(playlistId, newName));

  Future<void> _renamePlaylist(int playlistId, String newName) async {
    final trimmed = newName.trim();
    if (trimmed.isEmpty) return;
    final repo = _repository;
    if (repo != null) {
      await repo.renamePlaylist(playlistId, trimmed);
      _playlists = await repo.getPlaylists();
    } else {
      _playlists = [
        for (final p in _playlists)
          p.id == playlistId
              ? MusicPlaylist(
                  id: p.id,
                  name: trimmed,
                  trackIds: p.trackIds,
                  createdAt: p.createdAt,
                  updatedAt: DateTime.now(),
                )
              : p,
      ];
    }
    notifyListeners();
  }

  Future<int?> createPlaylistWithTracks(String name, List<String> trackIds) =>
      _editCollection(() => _createPlaylistWithTracks(name, trackIds));

  Future<int?> _createPlaylistWithTracks(
    String name,
    List<String> trackIds,
  ) async {
    final trimmed = name.trim();
    if (trimmed.isEmpty) return null;
    final ids = trackIds.toSet().toList();
    final knownIds = {for (final track in _rawTracks) track.id};
    if (!knownIds.containsAll(ids)) throw ArgumentError('导入歌单包含尚未索引的曲目');
    final repo = _repository;
    if (repo != null) {
      final id = await repo.createPlaylistWithTracks(trimmed, ids);
      _playlists = await repo.getPlaylists();
      notifyListeners();
      return id;
    }
    final id = await _createPlaylist(trimmed);
    if (id != null) {
      _playlists = [
        for (final playlist in _playlists)
          if (playlist.id == id)
            MusicPlaylist(
              id: id,
              name: playlist.name,
              trackIds: List.unmodifiable(ids),
              createdAt: playlist.createdAt,
              updatedAt: playlist.updatedAt,
            )
          else
            playlist,
      ];
      notifyListeners();
    }
    return id;
  }

  Future<void> setPlaylistTrackOrder(int playlistId, List<String> trackIds) =>
      _editCollection(() => _setPlaylistTrackOrder(playlistId, trackIds));

  Future<void> _setPlaylistTrackOrder(
    int playlistId,
    List<String> trackIds,
  ) async {
    final playlist = _playlists
        .where((item) => item.id == playlistId)
        .firstOrNull;
    if (playlist == null) throw StateError('歌单不存在');
    if (trackIds.length != playlist.trackIds.length ||
        trackIds.toSet().length != trackIds.length ||
        !playlist.trackIds.toSet().containsAll(trackIds)) {
      throw ArgumentError('排序必须包含歌单中的全部曲目且不能重复');
    }
    final repo = _repository;
    if (repo != null) {
      await repo.setPlaylistTrackOrder(playlistId, trackIds);
      _playlists = await repo.getPlaylists();
    } else {
      _playlists = [
        for (final item in _playlists)
          if (item.id == playlistId)
            MusicPlaylist(
              id: item.id,
              name: item.name,
              trackIds: List.unmodifiable(trackIds),
              createdAt: item.createdAt,
              updatedAt: DateTime.now(),
            )
          else
            item,
      ];
    }
    notifyListeners();
  }

  /// [newIndex] is the final index after removal, matching onReorderItem.
  Future<void> movePlaylistTrack(int playlistId, int oldIndex, int newIndex) =>
      _editCollection(() => _movePlaylistTrack(playlistId, oldIndex, newIndex));

  Future<void> _movePlaylistTrack(
    int playlistId,
    int oldIndex,
    int newIndex,
  ) async {
    final playlist = _playlists
        .where((item) => item.id == playlistId)
        .firstOrNull;
    if (playlist == null) throw StateError('歌单不存在');
    if (oldIndex < 0 ||
        oldIndex >= playlist.trackIds.length ||
        newIndex < 0 ||
        newIndex >= playlist.trackIds.length) {
      return;
    }
    if (oldIndex == newIndex) return;
    final ids = List<String>.from(playlist.trackIds);
    ids.insert(newIndex, ids.removeAt(oldIndex));
    await _setPlaylistTrackOrder(playlistId, ids);
  }

  Future<void> deletePlaylist(int playlistId) =>
      _editCollection(() => _deletePlaylist(playlistId));

  Future<void> _deletePlaylist(int playlistId) async {
    final repo = _repository;
    if (repo != null) {
      await repo.deletePlaylist(playlistId);
      _playlists = await repo.getPlaylists();
    } else {
      _playlists = _playlists.where((p) => p.id != playlistId).toList();
    }
    _playlistProjections.remove(playlistId);
    notifyListeners();
  }

  Future<void> addTrackToPlaylist(int playlistId, String trackId) =>
      addTracksToPlaylist(playlistId, [trackId]);

  Future<void> addTracksToPlaylist(int playlistId, Iterable<String> trackIds) {
    final ids = trackIds.toSet();
    return _editCollection(() => _addTracksToPlaylist(playlistId, ids));
  }

  Future<void> _addTracksToPlaylist(
    int playlistId,
    Set<String> trackIds,
  ) async {
    if (trackIds.isEmpty) return;
    _requireKnownTracks(trackIds);
    if (!_playlists.any((playlist) => playlist.id == playlistId)) {
      throw StateError('歌单不存在');
    }
    final repo = _repository;
    if (repo != null) {
      await repo.addTracksToPlaylist(playlistId, trackIds);
      _playlists = await repo.getPlaylists();
    } else {
      _playlists = [
        for (final p in _playlists)
          p.id == playlistId
              ? MusicPlaylist(
                  id: p.id,
                  name: p.name,
                  trackIds: List.unmodifiable({...p.trackIds, ...trackIds}),
                  createdAt: p.createdAt,
                  updatedAt: DateTime.now(),
                )
              : p,
      ];
    }
    notifyListeners();
  }

  Future<void> removeTrackFromPlaylist(int playlistId, String trackId) =>
      removeTracksFromPlaylist(playlistId, [trackId]);

  Future<void> removeTracksFromPlaylist(
    int playlistId,
    Iterable<String> trackIds,
  ) {
    final ids = trackIds.toSet();
    return _editCollection(() => _removeTracksFromPlaylist(playlistId, ids));
  }

  Future<void> _removeTracksFromPlaylist(
    int playlistId,
    Set<String> trackIds,
  ) async {
    if (trackIds.isEmpty) return;
    final repo = _repository;
    if (repo != null) {
      await repo.removeTracksFromPlaylist(playlistId, trackIds);
      _playlists = await repo.getPlaylists();
    } else {
      _playlists = [
        for (final p in _playlists)
          p.id == playlistId
              ? MusicPlaylist(
                  id: p.id,
                  name: p.name,
                  trackIds: List.unmodifiable(
                    p.trackIds.where((id) => !trackIds.contains(id)),
                  ),
                  createdAt: p.createdAt,
                  updatedAt: DateTime.now(),
                )
              : p,
      ];
    }
    notifyListeners();
  }

  /// Replaces in-memory tracks directly (useful for widget tests).
  void seedTracksForTesting(List<MusicTrack> tracks) {
    _requireAdmission();
    if (_disposed) return;
    _rawTracks = List<MusicTrack>.from(tracks);
    _tracksRevision++;
    _recomputeVisibleTracks();
    notifyListeners();
  }

  Future<bool> _reloadFromDatabase({int minimumRevision = 0}) async {
    final repo = _repository;
    if (repo == null || _disposed) return false;
    while (!_disposed) {
      final edits = _pendingCollectionEdits;
      await edits;
      if (_disposed) return false;
      if (!identical(edits, _pendingCollectionEdits)) continue;
      final generation = ++_reloadGeneration;
      final snapshot = await repo.loadCatalogSnapshot();
      if (snapshot.revision < minimumRevision) {
        throw const LibraryCatalogUnavailableException();
      }
      if (_disposed) return false;
      if (!identical(edits, _pendingCollectionEdits)) {
        // The edit revoked this read, but did not request a full reload of its
        // own. Read again after its real completion so an unrelated newly
        // downloaded row is not left invisible until the next manual refresh.
        continue;
      }
      if (generation != _reloadGeneration ||
          snapshot.revision < _catalogRevision) {
        return false;
      }
      _rawTracks = snapshot.tracks;
      _metadataOverrides = snapshot.metadataOverrides;
      _catalogRevision = snapshot.revision;
      _tracksRevision++;
      _favoriteIds = snapshot.favoriteIds;
      _favoritesRevision++;
      _playlists = snapshot.playlists;
      _recomputeVisibleTracks();
      return true;
    }
    return false;
  }

  void _recomputeVisibleTracks() {
    final result = LibraryMerge.merge(
      _rawTracks,
      keyword: _searchQuery,
      sourceFilter: _sourceFilter,
      sortOrder: _sortOrder,
      metadataOverrides: _metadataOverrides,
    );
    _visibleTracks = List.unmodifiable(result.tracks);
    _mergeStats = result.stats;
  }
}
