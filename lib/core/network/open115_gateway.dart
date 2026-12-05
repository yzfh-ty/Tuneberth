import '../../features/library/data/cloud_audio_metadata_reader.dart';
import '../../features/library/domain/audio_file_name.dart';
import '../../features/library/domain/music_track.dart';
import '../../features/playback/domain/playback_source.dart';
import '../auth/auth_session.dart';
import 'open115_client.dart';
import 'cloud115_gateway.dart';
import 'open115_config.dart';
import 'open115_exception.dart';
import 'open115_models.dart';

/// Concrete [Cloud115Gateway] backed by the official 115 OpenAPI.
class Open115Gateway implements Cloud115Gateway {
  Open115Gateway({
    required this._authSession,
    required this._client,
    this.pageSize = 200,
    this.downloadCacheTtl = const Duration(minutes: 20),
    this._metadataReader,
  });

  final AuthSession _authSession;
  final Open115Client _client;
  final int pageSize;
  final Duration downloadCacheTtl;
  final CloudAudioMetadataReader? _metadataReader;

  final Map<String, Open115FileItem> _knownItems = {};
  final Map<String, _CachedPlaybackSource> _downloadCache = {};
  int _cacheEpoch = -1;

  /// Changes whenever the owning account/session changes, including sign-out.
  @override
  int get sessionEpoch => _authSession.sessionEpoch;

  static String trackIdForFileId(String fileId) => '115:$fileId';

  static String extractFileId(String trackId) {
    return trackId.startsWith('115:') ? trackId.substring(4) : trackId;
  }

  @override
  void registerKnownTrack(MusicTrack track) {
    if (!track.isCloud || track.pickCode.isEmpty) return;
    _ensureCacheEpoch();
    final fileId = track.sourceId.isNotEmpty
        ? track.sourceId
        : extractFileId(track.id);
    _knownItems[track.id] = Open115FileItem(
      fileId: fileId,
      parentId: track.parentId,
      fileName: track.fileName.isNotEmpty ? track.fileName : track.title,
      isDirectory: false,
      pickCode: track.pickCode,
      sha1: track.sha1,
      fileSize: track.fileSize,
      extension: track.extension,
      modifiedAt: track.modifiedAt,
      playLongSeconds: track.duration?.inSeconds ?? 0,
      thumbnailUrl: track.artwork?.toString() ?? '',
    );
  }

  @override
  void invalidateDownloadCache([String? trackId]) {
    if (trackId == null) {
      _downloadCache.clear();
    } else {
      _downloadCache.remove(trackId);
    }
  }

  @override
  Future<List<MusicTrack>> listTracks(String directoryId) {
    return listTracksWithProgress(directoryId);
  }

  /// Recursively enumerates audio files starting from [directoryId].
  @override
  Future<List<MusicTrack>> listTracksWithProgress(
    String directoryId, {
    void Function(int scannedFolders, int foundTracks)? onProgress,
    bool Function()? isCancelled,
  }) async {
    _ensureCacheEpoch();
    final rootId = directoryId.trim().isEmpty ? '0' : directoryId.trim();
    final queue = <({String cid, String path})>[(cid: rootId, path: '')];
    final visitedDirs = <String>{rootId};
    final tracks = <MusicTrack>[];
    var scannedFolders = 0;

    while (queue.isNotEmpty) {
      if (isCancelled?.call() ?? false) {
        throw const Open115Exception(
          kind: Open115ErrorKind.cancelled,
          message: '云端扫描已取消',
        );
      }

      final current = queue.removeAt(0);
      final entries = await _listDirectoryAllPages(
        current.cid,
        isCancelled: isCancelled,
      );
      scannedFolders++;

      for (final item in entries) {
        final itemPath = current.path.isEmpty
            ? '/${item.fileName}'
            : '${current.path}/${item.fileName}';
        if (item.isDirectory) {
          if (item.fileId.isNotEmpty && visitedDirs.add(item.fileId)) {
            queue.add((cid: item.fileId, path: itemPath));
          }
          continue;
        }
        if (!Open115Config.isAudioFileName(item.fileName, item.extension)) {
          continue;
        }
        final track = _itemToTrack(item, itemPath);
        _knownItems[track.id] = item;
        tracks.add(track);
      }

      onProgress?.call(scannedFolders, tracks.length);
    }

    return tracks;
  }

  /// Lists immediate child folders under [parentId] for directory selection UI.
  @override
  Future<List<CloudFolder>> listFolders(String parentId) async {
    final cid = parentId.trim().isEmpty ? '0' : parentId.trim();
    final entries = await _listDirectoryAllPages(cid);
    return [
      for (final item in entries)
        if (item.isDirectory && item.fileId.isNotEmpty)
          CloudFolder(id: item.fileId, parentId: cid, name: item.fileName),
    ];
  }

  Future<List<Open115FileItem>> _listDirectoryAllPages(
    String cid, {
    bool Function()? isCancelled,
  }) async {
    final results = <Open115FileItem>[];
    var offset = 0;
    while (true) {
      if (isCancelled?.call() ?? false) {
        throw const Open115Exception(
          kind: Open115ErrorKind.cancelled,
          message: '云端扫描已取消',
        );
      }
      final page = await _authSession.runAuthenticated(
        (token) => _client.getFiles(
          accessToken: token,
          cid: cid,
          limit: pageSize,
          offset: offset,
          showDir: true,
        ),
      );
      if (page.items.isEmpty) {
        break;
      }
      results.addAll(page.items);
      if (page.totalCount > 0 && results.length >= page.totalCount) {
        break;
      }
      if (page.items.length < pageSize) {
        break;
      }
      offset += page.items.length;
    }
    return results;
  }

  @override
  Future<MusicTrack> getTrack(String trackId) async {
    _ensureCacheEpoch();
    final epoch = sessionEpoch;
    final cached = _knownItems[trackId];
    if (cached != null) {
      final track = await enrichTrack(
        _itemToTrack(cached, '/${cached.fileName}'),
      );
      _checkSessionEpoch(epoch);
      return track;
    }
    final fileId = extractFileId(trackId);
    final info = await _authSession.runAuthenticated(
      (token) => _client.getFolderInfo(accessToken: token, fileId: fileId),
    );
    _checkSessionEpoch(epoch);
    _knownItems[trackId] = info;
    final track = await enrichTrack(_itemToTrack(info, '/${info.fileName}'));
    _checkSessionEpoch(epoch);
    return track;
  }

  /// Optional, separately scheduled tag work. Folder enumeration remains usable
  /// if a CDN does not support ranges, a format is unsupported, or tags are bad.
  @override
  Future<MusicTrack> enrichTrack(
    MusicTrack track, {
    bool Function()? isCancelled,
  }) async {
    _ensureCacheEpoch();
    final reader = _metadataReader;
    final userId = _authSession.user?.userId ?? '';
    if (reader == null || userId.isEmpty || !track.isCloud) return track;
    final epoch = _authSession.sessionEpoch;
    bool cancelled() =>
        epoch != _authSession.sessionEpoch || (isCancelled?.call() ?? false);
    final enriched = await reader.enrich(
      track,
      cacheScope: '115:$userId',
      isCancelled: cancelled,
      resolveSource: (forceRefresh) => resolvePlayback(
        track.id,
        pickCode: track.pickCode,
        forceRefresh: forceRefresh,
      ),
    );
    return cancelled() ? track : enriched;
  }

  @override
  Future<List<MusicTrack>> enrichTracks(
    List<MusicTrack> tracks, {
    bool Function()? isCancelled,
    void Function(int completed, int total)? onProgress,
  }) async {
    final epoch = sessionEpoch;
    bool cancelled() => epoch != sessionEpoch || (isCancelled?.call() ?? false);
    final result = <MusicTrack>[];
    for (var index = 0; index < tracks.length; index++) {
      if (cancelled()) {
        result.addAll(tracks.skip(index));
        break;
      }
      result.add(await enrichTrack(tracks[index], isCancelled: cancelled));
      onProgress?.call(index + 1, tracks.length);
    }
    return result;
  }

  void dispose() => _metadataReader?.dispose();

  @override
  Future<PlaybackSource> resolvePlayback(
    String trackId, {
    String? pickCode,
    bool forceRefresh = false,
  }) async {
    _ensureCacheEpoch();
    final epoch = sessionEpoch;
    final now = DateTime.now();
    if (!forceRefresh) {
      final cached = _downloadCache[trackId];
      if (cached != null && cached.expiresAt.isAfter(now)) {
        return cached.source;
      }
    }

    var effectivePickCode = (pickCode ?? '').trim();
    final fileId = extractFileId(trackId);
    if (effectivePickCode.isEmpty) {
      effectivePickCode = _knownItems[trackId]?.pickCode ?? '';
    }
    if (effectivePickCode.isEmpty) {
      final info = await _authSession.runAuthenticated(
        (token) => _client.getFolderInfo(accessToken: token, fileId: fileId),
      );
      _checkSessionEpoch(epoch);
      _knownItems[trackId] = info;
      effectivePickCode = info.pickCode;
    }
    if (effectivePickCode.isEmpty) {
      throw const Open115Exception(
        kind: Open115ErrorKind.notFound,
        message: '该 115 曲目缺少提取码，无法解析播放地址',
      );
    }

    final download = await _authSession.runAuthenticated(
      (token) => _client.getDownloadUrl(
        accessToken: token,
        pickCode: effectivePickCode,
        expectedFileId: fileId,
      ),
    );
    _checkSessionEpoch(epoch);

    final expiresAt = DateTime.now().add(downloadCacheTtl);
    final source = PlaybackSource(
      trackId: trackId,
      uri: download.url,
      headers: {'User-Agent': download.userAgent},
      expiresAt: expiresAt,
    );
    _downloadCache[trackId] = _CachedPlaybackSource(
      source: source,
      expiresAt: expiresAt,
    );
    return source;
  }

  void _checkSessionEpoch(int epoch) {
    if (epoch != sessionEpoch) {
      throw const Open115Exception(
        kind: Open115ErrorKind.cancelled,
        message: '账号状态已变更，请重新选择曲目',
      );
    }
  }

  void _ensureCacheEpoch() {
    if (_cacheEpoch != _authSession.sessionEpoch) {
      _cacheEpoch = _authSession.sessionEpoch;
      _knownItems.clear();
      _downloadCache.clear();
    }
  }

  static MusicTrack _itemToTrack(Open115FileItem item, String cloudPath) {
    final parsed = parseTitleAndArtistFromFileName(item.fileName);
    final artwork = item.thumbnailUrl.isNotEmpty
        ? Uri.tryParse(item.thumbnailUrl)
        : null;
    return MusicTrack(
      id: trackIdForFileId(item.fileId),
      sourceId: item.fileId,
      sourceType: MusicSourceType.cloud115,
      title: parsed.title,
      artist: parsed.artist,
      duration: item.playLongSeconds > 0
          ? Duration(seconds: item.playLongSeconds)
          : null,
      artwork: artwork,
      fileName: item.fileName,
      extension: item.extension,
      fileSize: item.fileSize,
      sha1: item.sha1,
      pickCode: item.pickCode,
      parentId: item.parentId,
      filePath: cloudPath,
      modifiedAt: item.modifiedAt,
    );
  }

  /// Extracts a clean title and optional artist from common audio file names
  /// such as `"01. Artist - Song Title.flac"`.
  static ({String title, String artist}) parseTitleAndArtistFromFileName(
    String fileName,
  ) => parseAudioFileName(fileName);
}

final class _CachedPlaybackSource {
  const _CachedPlaybackSource({required this.source, required this.expiresAt});

  final PlaybackSource source;
  final DateTime expiresAt;
}
