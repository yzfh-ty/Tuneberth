import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../../core/auth/auth_session.dart';
import '../../../core/network/open115_exception.dart';
import '../../../core/storage/app_preferences.dart';
import '../data/tuneberth_library_repository.dart';
import '../domain/library_merge.dart';
import '../domain/music_playlist.dart';
import '../domain/music_track.dart';

/// Application state controller for the music library, favorites, playlists,
/// and cloud/local source synchronization.
class LibraryController extends ChangeNotifier {
  LibraryController({
    required this._authSession,
    this._repository,
    this._preferences,
  }) {
    _localFolders = List<String>.from(_preferences?.localFolders ?? const []);
    _cloudRootCid = _preferences?.open115RootCid ?? '0';
    _cloudRootName = _preferences?.open115RootName ?? '根目录';
  }

  final AuthSession _authSession;
  final TuneberthLibraryRepository? _repository;
  final AppPreferences? _preferences;

  List<MusicTrack> _rawTracks = const [];
  List<MusicTrack> _visibleTracks = const [];
  LibraryMergeStats _mergeStats = const LibraryMergeStats(
    sourceCount: 0,
    visibleCount: 0,
    duplicateCount: 0,
    localPreferredCount: 0,
    qualityPreferredCount: 0,
  );

  Set<String> _favoriteIds = {};
  List<MusicPlaylist> _playlists = const [];
  List<String> _localFolders = [];
  String _cloudRootCid = '0';
  String _cloudRootName = '根目录';

  String _searchQuery = '';
  LibrarySourceFilter _sourceFilter = LibrarySourceFilter.all;
  LibrarySortOrder _sortOrder = LibrarySortOrder.title;

  bool _isLoading = false;
  bool _isScanningCloud = false;
  bool _isScanningLocal = false;
  bool _scanCancelled = false;
  String? _scanStatus;
  String? _errorMessage;

  List<MusicTrack> get rawTracks => List<MusicTrack>.unmodifiable(_rawTracks);
  List<MusicTrack> get tracks => List<MusicTrack>.unmodifiable(_visibleTracks);
  LibraryMergeStats get mergeStats => _mergeStats;
  bool get hasAnyTracks => _rawTracks.isNotEmpty;

  Set<String> get favoriteIds => Set<String>.unmodifiable(_favoriteIds);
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
  bool get isScanning => _isScanningCloud || _isScanningLocal;
  String? get scanStatus => _scanStatus;
  String? get errorMessage => _errorMessage;

  List<MusicTrack> get favoriteTracks {
    if (_favoriteIds.isEmpty) return const [];
    final mergedAll = LibraryMerge.merge(_rawTracks).tracks;
    return [
      for (final track in mergedAll)
        if (_favoriteIds.contains(track.id)) track,
    ];
  }

  bool isFavorite(String trackId) => _favoriteIds.contains(trackId);

  List<MusicTrack> tracksForPlaylist(MusicPlaylist playlist) {
    if (playlist.trackIds.isEmpty) return const [];
    final byId = {for (final track in _rawTracks) track.id: track};
    return [
      for (final id in playlist.trackIds)
        if (byId.containsKey(id)) byId[id]!,
    ];
  }

  /// Loads cached tracks, favorites, and playlists from SQLite.
  Future<void> initialize() async {
    final repo = _repository;
    if (repo == null) return;
    _isLoading = true;
    notifyListeners();
    try {
      await _reloadFromDatabase();
    } catch (error) {
      _errorMessage = '读取本地曲库失败：$error';
    } finally {
      _isLoading = false;
      notifyListeners();
    }
  }

  void setSearchQuery(String query) {
    if (query == _searchQuery) return;
    _searchQuery = query;
    _recomputeVisibleTracks();
    notifyListeners();
  }

  void setSourceFilter(LibrarySourceFilter filter) {
    if (filter == _sourceFilter) return;
    _sourceFilter = filter;
    _recomputeVisibleTracks();
    notifyListeners();
  }

  void setSortOrder(LibrarySortOrder order) {
    if (order == _sortOrder) return;
    _sortOrder = order;
    _recomputeVisibleTracks();
    notifyListeners();
  }

  void cancelScan() {
    _scanCancelled = true;
  }

  Future<void> setCloudRoot({required String cid, required String name}) async {
    _cloudRootCid = cid.trim().isEmpty ? '0' : cid.trim();
    _cloudRootName = name.trim().isEmpty ? '根目录' : name.trim();
    await _preferences?.setOpen115Root(
      cid: _cloudRootCid,
      name: _cloudRootName,
    );
    notifyListeners();
  }

  Future<void> syncCloud() async {
    final repo = _repository;
    if (repo == null || !_authSession.isConnected || _isScanningCloud) return;

    _isScanningCloud = true;
    _scanCancelled = false;
    _errorMessage = null;
    _scanStatus = '正在扫描 115 网盘（$_cloudRootName）…';
    notifyListeners();

    try {
      await repo.syncCloudDirectory(
        _cloudRootCid,
        onProgress: (folders, tracks) {
          _scanStatus = '正在扫描 115 网盘：已扫描 $folders 个目录，发现 $tracks 首歌曲';
          notifyListeners();
        },
        isCancelled: () => _scanCancelled,
      );
      await _reloadFromDatabase();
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
  }

  Future<void> clearCloudData() async {
    await _repository?.clearCloudTracks();
    await _reloadFromDatabase();
    notifyListeners();
  }

  Future<void> addLocalFolder(String folderPath) async {
    final trimmed = folderPath.trim();
    if (trimmed.isEmpty) return;
    if (_localFolders.any((f) => f.toLowerCase() == trimmed.toLowerCase())) {
      return;
    }
    _localFolders = [..._localFolders, trimmed];
    await _preferences?.setLocalFolders(_localFolders);
    notifyListeners();
    await syncLocal();
  }

  Future<void> removeLocalFolder(String folderPath) async {
    _localFolders = _localFolders
        .where((f) => f.toLowerCase() != folderPath.toLowerCase())
        .toList();
    await _preferences?.setLocalFolders(_localFolders);
    notifyListeners();
    await syncLocal();
  }

  Future<void> syncLocal() async {
    final repo = _repository;
    if (repo == null || _isScanningLocal) return;

    _isScanningLocal = true;
    _scanCancelled = false;
    _errorMessage = null;
    _scanStatus = '正在扫描本地音乐文件夹…';
    notifyListeners();

    try {
      await repo.syncLocalFolders(
        _localFolders,
        onProgress: (files, tracks) {
          _scanStatus = '正在扫描本地文件夹：已检查 $files 个音频文件，索引 $tracks 首';
          notifyListeners();
        },
        isCancelled: () => _scanCancelled,
      );
      await _reloadFromDatabase();
      _scanStatus = null;
    } catch (error) {
      _errorMessage = '本地文件夹扫描失败：$error';
      _scanStatus = null;
    } finally {
      _isScanningLocal = false;
      notifyListeners();
    }
  }

  Future<void> syncAll() async {
    if (_localFolders.isNotEmpty) {
      await syncLocal();
    }
    if (_authSession.isConnected) {
      await syncCloud();
    }
  }

  Future<void> toggleFavorite(String trackId) async {
    final next = !_favoriteIds.contains(trackId);
    final updated = Set<String>.from(_favoriteIds);
    if (next) {
      updated.add(trackId);
    } else {
      updated.remove(trackId);
    }
    _favoriteIds = updated;
    notifyListeners();
    await _repository?.setFavorite(trackId, next);
  }

  Future<int?> createPlaylist(String name) async {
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

  Future<void> renamePlaylist(int playlistId, String newName) async {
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

  Future<void> deletePlaylist(int playlistId) async {
    final repo = _repository;
    if (repo != null) {
      await repo.deletePlaylist(playlistId);
      _playlists = await repo.getPlaylists();
    } else {
      _playlists = _playlists.where((p) => p.id != playlistId).toList();
    }
    notifyListeners();
  }

  Future<void> addTrackToPlaylist(int playlistId, String trackId) async {
    final repo = _repository;
    if (repo != null) {
      await repo.addTrackToPlaylist(playlistId, trackId);
      _playlists = await repo.getPlaylists();
    } else {
      _playlists = [
        for (final p in _playlists)
          p.id == playlistId && !p.trackIds.contains(trackId)
              ? MusicPlaylist(
                  id: p.id,
                  name: p.name,
                  trackIds: [...p.trackIds, trackId],
                  createdAt: p.createdAt,
                  updatedAt: DateTime.now(),
                )
              : p,
      ];
    }
    notifyListeners();
  }

  Future<void> removeTrackFromPlaylist(int playlistId, String trackId) async {
    final repo = _repository;
    if (repo != null) {
      await repo.removeTrackFromPlaylist(playlistId, trackId);
      _playlists = await repo.getPlaylists();
    } else {
      _playlists = [
        for (final p in _playlists)
          p.id == playlistId
              ? MusicPlaylist(
                  id: p.id,
                  name: p.name,
                  trackIds: p.trackIds.where((id) => id != trackId).toList(),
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
    _rawTracks = List<MusicTrack>.from(tracks);
    _recomputeVisibleTracks();
    notifyListeners();
  }

  Future<void> _reloadFromDatabase() async {
    final repo = _repository;
    if (repo == null) return;
    _rawTracks = await repo.loadAllRawTracks();
    _favoriteIds = await repo.getFavoriteIds();
    _playlists = await repo.getPlaylists();
    _recomputeVisibleTracks();
  }

  void _recomputeVisibleTracks() {
    final result = LibraryMerge.merge(
      _rawTracks,
      keyword: _searchQuery,
      sourceFilter: _sourceFilter,
      sortOrder: _sortOrder,
    );
    _visibleTracks = result.tracks;
    _mergeStats = result.stats;
  }
}
