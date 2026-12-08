import 'dart:io';
import 'dart:math';

import 'package:path/path.dart' as p;

import '../../../core/network/open115_exception.dart';
import '../../../core/network/cloud115_gateway.dart';
import '../../../core/storage/music_database.dart';
import '../domain/library_merge.dart';
import '../domain/library_catalog_snapshot.dart';
import '../domain/library_repository.dart';
import '../domain/local_folder_relocation.dart';
import '../domain/music_playlist.dart';
import '../domain/track_metadata_override.dart';
import '../domain/music_track.dart';
import 'local_audio_file_import.dart';
import 'local_library_scanner.dart';
import 'local_path_identity.dart';

/// Concrete [LibraryRepository] backed by SQLite, 115 OpenAPI, and local folders.
class TuneberthLibraryRepository implements LibraryRepository {
  TuneberthLibraryRepository({
    required this._database,
    required this._cloudGateway,
    required this._localScanner,
  });

  final MusicDatabase _database;
  final Cloud115Gateway _cloudGateway;
  final LocalLibraryScanner _localScanner;
  int _cloudLibraryGeneration = 0;
  int _cloudMetadataGeneration = 0;
  Future<void> _pendingLocalOperations = Future<void>.value();
  final _relocationPlans = Expando<_IssuedRelocationPlan>();

  /// Legacy preferences are imported once; later the SQLite source list wins.
  Future<List<String>> initializeLocalSources(List<String> fallbackRoots) {
    final roots = List<String>.of(fallbackRoots);
    return _serializeLocalOperation(
      () => _database.initializeLocalSources(roots),
    );
  }

  Future<void> setLocalSources(List<String> roots) {
    final selected = List<String>.of(roots);
    return _serializeLocalOperation(() => _database.setLocalSources(selected));
  }

  /// Verifies an already moved/copied directory without changing either files
  /// or the index. Identity comes from the old rows, never a hash-only guess.
  Future<LocalFolderRelocationPlan> prepareLocalFolderRelocation(
    String oldRoot,
    String newRoot, {
    bool Function()? isCancelled,
    void Function(int checked, int total)? onProgress,
  }) => _serializeLocalOperation(() async {
    final snapshot = await _database.getLocalLibrarySnapshot();
    final plan = await _prepareRelocationSnapshot(
      snapshot,
      oldRoot,
      newRoot,
      isCancelled: isCancelled,
      onProgress: onProgress,
    );
    // An Expando both binds the preview to its issuing repository and avoids
    // retaining abandoned confirmations or placing a forgeable token in it.
    _relocationPlans[plan] = _IssuedRelocationPlan();
    return plan;
  });

  Future<LocalFolderRelocationResult> commitLocalFolderRelocation(
    LocalFolderRelocationPlan plan, {
    bool Function()? isCancelled,
    Future<LocalFolderRelocationResult> Function(
      Future<LocalFolderRelocationResult> Function() write,
    )?
    runWithCommit,
  }) {
    final issued = _relocationPlans[plan];
    if (issued == null || issued.claimed) {
      return Future.error(
        const LocalFolderRelocationException(
          '目录核对计划无效或已使用，请重新选择并核对',
          isStale: true,
        ),
      );
    }
    // Claim synchronously, so two callers cannot enqueue the same preview.
    issued.claimed = true;
    return _serializeLocalOperation(() async {
      _checkRelocationCancelled(isCancelled);
      final snapshot = await _database.getLocalLibrarySnapshot();
      if (snapshot.revision != plan.expectedRevision) {
        throw const LocalFolderRelocationException(
          '本地音乐库已发生变化，请重新核对目录后重试',
          isStale: true,
        );
      }
      // Rehash, re-resolve paths and recheck exclusions at the commit boundary.
      // The revision CAS inside SQLite still protects against out-of-band
      // catalog changes while this filesystem verification is in flight.
      final verified = await _prepareRelocationSnapshot(
        snapshot,
        plan.oldRoot,
        plan.newRoot,
        isCancelled: isCancelled,
      );
      // Avoid entering the player's selection gate for a preview that is
      // already known to be stale after the lengthy filesystem verification.
      final current = await _database.getLocalLibrarySnapshot();
      if (current.revision != plan.expectedRevision) {
        throw const LocalFolderRelocationException(
          '本地音乐库已发生变化，请重新核对目录后重试',
          isStale: true,
        );
      }
      _checkRelocationCancelled(isCancelled);
      // Lengthy full-file hashing stays outside the player's selection gate.
      // The gate wraps only final path/stat checks and the SQLite transaction.
      Future<LocalFolderRelocationResult>? writing;
      var acceptingWrite = true;
      Future<LocalFolderRelocationResult> write() {
        if (!acceptingWrite || writing != null) {
          return Future.error(
            const LocalFolderRelocationException(
              '目录提交操作已使用，请重新核对后重试',
              isStale: true,
            ),
          );
        }
        return writing = () async {
          _checkRelocationCancelled(isCancelled);
          await _recheckRelocationTargetFiles(
            verified,
            snapshot.roots!,
            isCancelled,
          );
          var cancelledBeforeCommit = false;
          await _database.syncTracksForSource(
            MusicSourceType.local,
            verified.tracks,
            expectedLocalRevision: plan.expectedRevision,
            localRoots: verified.roots,
            relocatePinnedIdentities: true,
            isCancelled: () {
              cancelledBeforeCommit |= isCancelled?.call() ?? false;
              return cancelledBeforeCommit;
            },
          );
          if (cancelledBeforeCommit) _checkRelocationCancelled(() => true);
          return LocalFolderRelocationResult(
            roots: verified.roots,
            tracks: verified.tracks,
            affectedTrackIds: verified.affectedTrackIds,
          );
        }();
      }

      Object? callbackError;
      StackTrace? callbackStack;
      try {
        if (runWithCommit == null) {
          await write();
        } else {
          await runWithCommit(write);
        }
      } catch (error, stack) {
        callbackError = error;
        callbackStack = stack;
      } finally {
        acceptingWrite = false;
      }
      // An accepted write owns the durable outcome, even when a callback fails
      // after starting it. Returning its Future also keeps this serialized slot
      // occupied until the actual database work has finished.
      if (writing != null) return writing!;
      if (callbackError != null) {
        Error.throwWithStackTrace(callbackError, callbackStack!);
      }
      throw const LocalFolderRelocationException('目录核对已完成，但未提交更新');
    });
  }

  Future<void> _recheckRelocationTargetFiles(
    LocalFolderRelocationPlan plan,
    List<String> originalRoots,
    bool Function()? isCancelled,
  ) async {
    _checkRelocationCancelled(isCancelled);
    await _validateRelocationRoots(originalRoots, plan.oldRoot, plan.newRoot);
    try {
      await _localScanner.validateRelocationRoot(
        plan.newRoot,
        isCancelled: isCancelled,
      );
    } on LocalLibraryScanException catch (error) {
      throw LocalFolderRelocationException(
        error.message,
        isCancelled: error.isCancelled,
      );
    } on FileSystemException {
      throw const LocalFolderRelocationException('目标音乐文件夹暂不可访问，请重新核对');
    }
    for (final track in plan.tracks) {
      if (!plan.affectedTrackIds.contains(track.id)) continue;
      _checkRelocationCancelled(isCancelled);
      try {
        final file = File(track.filePath);
        final type = await FileSystemEntity.type(file.path, followLinks: false);
        final canonical = await file.resolveSymbolicLinks();
        final stat = await file.stat();
        if (type != FileSystemEntityType.file ||
            !LocalPathIdentity.samePath(canonical, file.path) ||
            stat.size != track.fileSize ||
            stat.modified.microsecondsSinceEpoch != track.fileModifiedMicros) {
          throw const LocalFolderRelocationException('目标曲目在核对后发生变化，请重新核对');
        }
      } on FileSystemException {
        throw const LocalFolderRelocationException('目标曲目在核对后不可访问，请重新核对');
      }
    }
    _checkRelocationCancelled(isCancelled);
  }

  Future<LocalFolderRelocationPlan> _prepareRelocationSnapshot(
    LocalLibrarySnapshot snapshot,
    String oldRoot,
    String newRoot, {
    bool Function()? isCancelled,
    void Function(int checked, int total)? onProgress,
  }) async {
    _checkRelocationCancelled(isCancelled);
    final roots = snapshot.roots;
    if (roots == null) {
      throw const LocalFolderRelocationException('请先载入本地音乐来源后重试');
    }
    if (!_ordinaryAbsoluteRoot(oldRoot) || !_ordinaryAbsoluteRoot(newRoot)) {
      throw const LocalFolderRelocationException('请选择普通本地音乐文件夹');
    }
    final from = p.normalize(p.absolute(oldRoot));
    final to = p.normalize(p.absolute(newRoot));
    final oldKey = _localPathKey(from);
    final rootIndex = await _validateRelocationRoots(roots, from, to);
    final affected = <MusicTrack>[];
    final sourcePaths = <String>{};
    for (final track in snapshot.tracks) {
      if (track.filePath.isEmpty || track.filePath.startsWith('content://')) {
        continue;
      }
      final key = _localPathKey(track.filePath);
      if (!p.isWithin(oldKey, key)) continue;
      if (!sourcePaths.add(key)) {
        throw const LocalFolderRelocationException('原目录存在重复音乐身份，请整理曲库后重试');
      }
      if (!RegExp(r'^[a-fA-F0-9]{40}$').hasMatch(track.sha1) ||
          track.fileSize < 0) {
        throw const LocalFolderRelocationException('部分原曲目缺少内容指纹，请恢复原目录并扫描后重试');
      }
      affected.add(track);
    }
    if (affected.isEmpty) {
      throw const LocalFolderRelocationException('原目录没有可重新定位的已入库歌曲');
    }
    final List<MusicTrack> targets;
    try {
      targets = await _localScanner.scanRelocationFolder(
        to,
        isCancelled: isCancelled,
        onProgress: onProgress,
      );
    } on LocalLibraryScanException catch (error) {
      throw LocalFolderRelocationException(
        error.message,
        isCancelled: error.isCancelled,
      );
    } catch (_) {
      throw const LocalFolderRelocationException('目标音乐文件夹无法完整读取，请检查后重试');
    }
    _checkRelocationCancelled(isCancelled);
    final targetByRelative = <String, MusicTrack>{};
    for (final target in targets) {
      final relative = LocalPathIdentity.normalize(
        p.relative(target.filePath, from: to),
      );
      if (targetByRelative.containsKey(relative)) {
        throw const LocalFolderRelocationException('目标目录存在重复路径，无法安全重新定位');
      }
      targetByRelative[relative] = target;
    }
    final affectedIds = {for (final track in affected) track.id};
    final allRows = await _database.getAllTracks();
    final occupiedPaths = {
      for (final track in allRows)
        if (!affectedIds.contains(track.id) &&
            track.isLocal &&
            track.filePath.isNotEmpty &&
            !track.filePath.startsWith('content://'))
          _localPathKey(track.filePath),
    };
    final replacements = <String, MusicTrack>{};
    for (final original in affected) {
      final relative = LocalPathIdentity.normalize(
        p.relative(original.filePath, from: from),
      );
      final target = targetByRelative[relative];
      if (target == null) {
        throw const LocalFolderRelocationException('新目录缺少原曲目，未更改音乐来源');
      }
      if (target.fileSize != original.fileSize ||
          target.sha1.toLowerCase() != original.sha1.toLowerCase()) {
        throw const LocalFolderRelocationException('新目录中的曲目内容与原记录不同，未更改音乐来源');
      }
      if (occupiedPaths.contains(_localPathKey(target.filePath))) {
        throw const LocalFolderRelocationException('目标曲目已属于另一条曲库记录，请先整理后重试');
      }
      replacements[original.id] = target.copyWith(
        id: original.id,
        sourceId: LocalAudioFileImport.isStandalone(original)
            ? original.sourceId
            : to,
        localIdentityPinned: true,
      );
    }
    _checkRelocationCancelled(isCancelled);
    return LocalFolderRelocationPlan(
      oldRoot: from,
      newRoot: to,
      expectedRevision: snapshot.revision,
      roots: [
        for (var index = 0; index < roots.length; index++)
          index == rootIndex ? to : roots[index],
      ],
      tracks: [
        for (final track in snapshot.tracks) replacements[track.id] ?? track,
      ],
      affectedTrackIds: affectedIds,
    );
  }

  static bool _ordinaryAbsoluteRoot(String root) =>
      root.trim().isNotEmpty &&
      !root.startsWith('content://') &&
      p.isAbsolute(root);

  static bool _pathsOverlap(String a, String b) =>
      a == b || p.isWithin(a, b) || p.isWithin(b, a);

  static Future<int> _validateRelocationRoots(
    List<String> roots,
    String from,
    String to,
  ) async {
    final oldKey = _localPathKey(from);
    final newKey = _localPathKey(to);
    final rootIndex = roots.indexWhere(
      (root) => !root.startsWith('content://') && _localPathKey(root) == oldKey,
    );
    if (rootIndex < 0) {
      throw const LocalFolderRelocationException('原文件夹已不在音乐来源中，请刷新后重试');
    }
    if (_pathsOverlap(oldKey, newKey)) {
      throw const LocalFolderRelocationException('新旧目录不能相同或互相包含');
    }
    final oldCanonical = await _existingCanonicalDirectory(from);
    final oldPaths = {oldKey, ?oldCanonical};
    if (oldPaths.any((path) => _pathsOverlap(path, newKey))) {
      throw const LocalFolderRelocationException('新旧目录的实际位置不能重叠');
    }
    for (var index = 0; index < roots.length; index++) {
      if (index == rootIndex || roots[index].startsWith('content://')) continue;
      final root = roots[index];
      final paths = {
        _localPathKey(root),
        ?await _existingCanonicalDirectory(root),
      };
      if (paths.any(
        (path) =>
            _pathsOverlap(path, newKey) ||
            oldPaths.any((oldPath) => _pathsOverlap(path, oldPath)),
      )) {
        throw const LocalFolderRelocationException('所选目录与其他音乐来源重叠，请先整理来源');
      }
    }
    return rootIndex;
  }

  static Future<String?> _existingCanonicalDirectory(String path) async {
    try {
      final directory = Directory(path);
      return await directory.exists()
          ? _localPathKey(await directory.resolveSymbolicLinks())
          : null;
    } on FileSystemException {
      throw const LocalFolderRelocationException('已有音乐来源暂不可访问，请恢复后重试');
    }
  }

  static void _checkRelocationCancelled(bool Function()? isCancelled) {
    if (isCancelled?.call() ?? false) {
      throw const LocalFolderRelocationException(
        '已取消重新定位，原音乐来源已保留',
        isCancelled: true,
      );
    }
  }

  /// Cancels tag work independently from the directory snapshot transaction.
  void cancelCloudMetadata() => _cloudMetadataGeneration++;

  @override
  Future<List<MusicTrack>> loadTracks() async {
    final snapshot = await _database.getCatalogSnapshot();
    final all = snapshot.tracks;
    for (final track in all) {
      if (track.isCloud) {
        _cloudGateway.registerKnownTrack(track);
      }
    }
    return LibraryMerge.merge(
      all,
      metadataOverrides: snapshot.metadataOverrides,
    ).tracks;
  }

  @override
  Future<List<MusicTrack>> search(String query) async {
    final snapshot = await _database.getCatalogSnapshot();
    return LibraryMerge.merge(
      snapshot.tracks,
      keyword: query,
      metadataOverrides: snapshot.metadataOverrides,
    ).tracks;
  }

  Future<void> saveMetadataOverride(
    MusicTrack expectedSource,
    TrackMetadataOverride? expectedOverride,
    TrackMetadataOverride? value,
  ) => _database.saveMetadataOverride(expectedSource, expectedOverride, value);

  Future<List<MusicTrack>> loadAllRawTracks() async {
    final all = await _database.getAllTracks();
    for (final track in all) {
      if (track.isCloud) {
        _cloudGateway.registerKnownTrack(track);
      }
    }
    return all;
  }

  /// Reloads committed owner changes without writing a download projection
  /// back into the catalog. An unavailable connection is never an empty source.
  Future<LibraryCatalogSnapshot> loadCatalogSnapshot() async {
    final snapshot = await _database.getCatalogSnapshot();
    for (final track in snapshot.tracks) {
      if (track.isCloud) _cloudGateway.registerKnownTrack(track);
    }
    return snapshot;
  }

  Future<List<MusicTrack>> syncCloudDirectory(
    String directoryId, {
    void Function(int scannedFolders, int foundTracks)? onProgress,
    bool Function()? isCancelled,
  }) async {
    cancelCloudMetadata();
    final generation = ++_cloudLibraryGeneration;
    final sessionEpoch = _cloudGateway.sessionEpoch;
    bool cancelled() =>
        generation != _cloudLibraryGeneration ||
        sessionEpoch != _cloudGateway.sessionEpoch ||
        (isCancelled?.call() ?? false);
    final existingCloud = await _database.getTracksBySource(
      MusicSourceType.cloud115,
    );
    final existingById = {for (final track in existingCloud) track.id: track};

    final fetched = await _cloudGateway.listTracksWithProgress(
      directoryId,
      onProgress: onProgress,
      isCancelled: cancelled,
    );
    if (cancelled()) {
      throw const Open115Exception(
        kind: Open115ErrorKind.cancelled,
        message: '云端扫描已取消，原有音乐库已保留',
      );
    }

    // Preserve previously cached metadata/lyrics/covers for unchanged cloud files.
    final merged = [
      for (final track in fetched)
        _preserveCachedCloudMetadata(track, existingById[track.id]),
    ];

    await _database.syncTracksForSource(
      MusicSourceType.cloud115,
      merged,
      isCancelled: cancelled,
    );
    if (cancelled()) {
      throw const Open115Exception(
        kind: Open115ErrorKind.cancelled,
        message: '云端扫描已取消，原有音乐库已保留',
      );
    }
    for (final track in merged) {
      _cloudGateway.registerKnownTrack(track);
    }
    return merged;
  }

  Future<void> clearCloudTracks() {
    _cloudLibraryGeneration++;
    cancelCloudMetadata();
    _cloudGateway.invalidateDownloadCache();
    return _database.deleteTracksBySource(MusicSourceType.cloud115);
  }

  /// Reconciles verified device downloads independently of cloud and folder
  /// snapshots. Their stable IDs can participate in playlists and history.
  Future<void> syncOfflineTracks(List<MusicTrack> tracks) =>
      _database.syncTracksForSource(MusicSourceType.offline, tracks);

  /// Runs after directory synchronization, without replacing any source rows.
  /// Cancelling or failing tag reads preserves the already committed directory.
  Future<int> enrichCloudMetadata({
    void Function(int completed, int total)? onProgress,
    void Function(MusicTrack track)? onTrackUpdated,
    bool Function()? isCancelled,
  }) async {
    final libraryGeneration = _cloudLibraryGeneration;
    final metadataGeneration = ++_cloudMetadataGeneration;
    final sessionEpoch = _cloudGateway.sessionEpoch;
    bool cancelled() =>
        libraryGeneration != _cloudLibraryGeneration ||
        metadataGeneration != _cloudMetadataGeneration ||
        sessionEpoch != _cloudGateway.sessionEpoch ||
        (isCancelled?.call() ?? false);
    if (cancelled()) return 0;
    final tracks = await _database.getTracksBySource(MusicSourceType.cloud115);
    var updated = 0;
    for (var index = 0; index < tracks.length; index++) {
      if (cancelled()) break;
      final original = tracks[index];
      try {
        final enriched = await _cloudGateway.enrichTrack(
          original,
          isCancelled: cancelled,
        );
        if (cancelled()) break;
        if (!identical(enriched, original) &&
            await _database.updateCloudMetadataIfUnchanged(
              original,
              enriched,
              isCancelled: cancelled,
            )) {
          updated++;
          if (!cancelled()) onTrackUpdated?.call(enriched);
        }
      } catch (_) {
        // Optional metadata or cache failures do not invalidate the directory.
        // Never surface a raw transport error that might contain a signed URL.
      }
      if (!cancelled()) onProgress?.call(index + 1, tracks.length);
    }
    return updated;
  }

  Future<List<MusicTrack>> syncLocalFolders(
    List<String> folders, {
    void Function(int scannedFiles, int foundTracks)? onProgress,
    bool Function()? isCancelled,
  }) {
    final selectedFolders = List<String>.of(folders);
    return _serializeLocalOperation(
      () => _syncLocalFolders(
        selectedFolders,
        onProgress: onProgress,
        isCancelled: isCancelled,
      ),
    );
  }

  Future<List<MusicTrack>> _syncLocalFolders(
    List<String> folders, {
    void Function(int scannedFiles, int foundTracks)? onProgress,
    bool Function()? isCancelled,
  }) async {
    _checkLocalScanCancelled(isCancelled);
    final snapshot = await _database.getLocalLibrarySnapshot();
    final existingLocal = snapshot.tracks;
    final existingById = {for (final track in existingLocal) track.id: track};

    final scanned = folders.isEmpty
        ? <MusicTrack>[]
        : await _localScanner.scanFolders(
            folders,
            existingById: existingById,
            onProgress: onProgress,
            isCancelled: isCancelled,
          );

    _checkLocalScanCancelled(isCancelled);
    final next = _mergeLocalSnapshot(
      existingLocal,
      scanned,
      keepFolderTracks: false,
      reservedIdentityIds: snapshot.reservedIdentityIds,
    );
    var cancelledBeforeCommit = false;
    await _database.syncTracksForSource(
      MusicSourceType.local,
      next,
      trackIdMigrations: _localIdMigrations(existingLocal, next),
      expectedLocalRevision: snapshot.revision,
      isCancelled: () {
        cancelledBeforeCommit = isCancelled?.call() ?? false;
        return cancelledBeforeCommit;
      },
    );
    if (cancelledBeforeCommit) _checkLocalScanCancelled(() => true);
    return next;
  }

  /// Imports exactly the selected files, preserving their selection order.
  /// Reads and the complete local snapshot transaction share the folder queue.
  Future<LocalAudioImportResult> importLocalFiles(
    List<String> paths, {
    bool Function()? isCancelled,
  }) {
    final selected = List<String>.of(paths);
    return _serializeLocalOperation(
      () => _importLocalSelection(
        selected.length,
        (existing) => _localScanner.scanFiles(
          selected,
          existingById: existing,
          isCancelled: isCancelled,
        ),
        isCancelled: isCancelled,
      ),
    );
  }

  /// Platform document imports require a durable read grant before calling.
  /// Offline/cloud rows are rejected, rather than relabelled as local files.
  Future<LocalAudioImportResult> importLocalTracks(
    Iterable<MusicTrack> tracks, {
    bool Function()? isCancelled,
  }) {
    final selected = List<MusicTrack>.of(tracks);
    if (selected.any(
      (track) => track.sourceType != MusicSourceType.local || track.isTemporary,
    )) {
      return Future<LocalAudioImportResult>.error(
        ArgumentError('单文件导入只能包含有持久读取权限的本地音频'),
      );
    }
    return _serializeLocalOperation(
      () => _importLocalSelection(
        selected.length,
        (existing) => _localScanner.prepareImportedTracks(
          selected,
          existingById: existing,
          isCancelled: isCancelled,
        ),
        isCancelled: isCancelled,
      ),
    );
  }

  /// Removes standalone imports from the index, never from device storage.
  /// Folder/cloud/offline rows and unselected saved associations are retained.
  /// Returns only IDs removed by this committed transaction; a cancellation
  /// before its first write leaves the complete previous library untouched.
  Future<Set<String>> removeImportedLocalTracks(
    Iterable<String> ids, {
    bool Function()? isCancelled,
  }) {
    final selected = Set<String>.of(ids);
    return _serializeLocalOperation(() async {
      if (selected.isEmpty || (isCancelled?.call() ?? false)) {
        return const <String>{};
      }
      try {
        final snapshot = await _database.getLocalLibrarySnapshot();
        final existing = snapshot.tracks;
        if (isCancelled?.call() ?? false) return const <String>{};
        final removed = <String>{
          for (final track in existing)
            if (selected.contains(track.id) &&
                LocalAudioFileImport.isStandalone(track))
              track.id,
        };
        if (removed.isEmpty) return const <String>{};
        var cancelledBeforeCommit = false;
        await _database.syncTracksForSource(
          MusicSourceType.local,
          [
            for (final track in existing)
              if (!removed.contains(track.id)) track,
          ],
          expectedLocalRevision: snapshot.revision,
          isCancelled: () {
            cancelledBeforeCommit |= isCancelled?.call() ?? false;
            return cancelledBeforeCommit;
          },
        );
        // A cancellation after writes started cannot undo the committed
        // transaction, so report its actual outcome rather than a false no-op.
        return cancelledBeforeCommit
            ? const <String>{}
            : Set<String>.unmodifiable(removed);
      } catch (_) {
        // Storage errors may contain private database/filesystem paths.
        throw StateError('移除本地导入失败，请重试');
      }
    });
  }

  Future<LocalAudioImportResult> _importLocalSelection(
    int selectedCount,
    Future<LocalAudioImportResult> Function(Map<String, MusicTrack>) read, {
    bool Function()? isCancelled,
  }) async {
    LocalAudioImportResult? staged;
    try {
      if (isCancelled?.call() ?? false) {
        return LocalAudioImportResult(cancelledCount: selectedCount);
      }
      final snapshot = await _database.getLocalLibrarySnapshot();
      final existing = snapshot.tracks;
      staged = await read({for (final track in existing) track.id: track});
      if (isCancelled?.call() ?? false) {
        return staged.withoutStagedTracks(cancelled: true);
      }
      if (staged.tracks.isEmpty) return staged;
      final next = _mergeLocalSnapshot(
        existing,
        staged.tracks,
        keepFolderTracks: true,
        reservedIdentityIds: snapshot.reservedIdentityIds,
      );
      var cancelledBeforeCommit = false;
      await _database.syncTracksForSource(
        MusicSourceType.local,
        next,
        trackIdMigrations: _localIdMigrations(existing, next),
        expectedLocalRevision: snapshot.revision,
        isCancelled: () {
          cancelledBeforeCommit = isCancelled?.call() ?? false;
          return cancelledBeforeCommit;
        },
      );
      return cancelledBeforeCommit
          ? staged.withoutStagedTracks(cancelled: true)
          : _committedImportResult(staged, next);
    } catch (_) {
      // Neither filesystem nor SQLite exceptions are safe UI diagnostics:
      // they can include private paths. No staged row is reported as saved.
      return staged?.withoutStagedTracks(cancelled: false) ??
          LocalAudioImportResult(errorCount: selectedCount);
    }
  }

  Future<T> _serializeLocalOperation<T>(Future<T> Function() operation) {
    final result = _pendingLocalOperations.then((_) => operation());
    _pendingLocalOperations = result.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    return result;
  }

  static List<MusicTrack> _mergeLocalSnapshot(
    List<MusicTrack> existing,
    List<MusicTrack> updated, {
    required bool keepFolderTracks,
    Set<String> reservedIdentityIds = const {},
  }) {
    final existingByPath = {
      for (final track in existing)
        if (track.filePath.isNotEmpty) _localPathKey(track.filePath): track,
    };
    final existingById = {for (final track in existing) track.id: track};
    final reserved = Set<String>.of(reservedIdentityIds)
      ..addAll(
        existing
            .where((track) => track.localIdentityPinned)
            .map((track) => track.id),
      );
    final usedIds = {
      ...existingById.keys,
      ...updated.map((track) => track.id),
      ...reserved,
    };
    final refreshed = <MusicTrack>[];
    for (final track in updated) {
      final previous =
          existingByPath[_localPathKey(track.filePath)] ??
          (track.filePath.startsWith('content://')
              ? existingById[track.id]
              : null);
      var resolved = track;
      if (!track.filePath.startsWith('content://')) {
        if (previous?.localIdentityPinned == true) {
          resolved = track.copyWith(
            id: previous!.id,
            localIdentityPinned: true,
          );
        } else if (reserved.contains(track.id)) {
          final id = _newLocalIdentity(usedIds);
          usedIds.add(id);
          reserved.add(id);
          resolved = track.copyWith(id: id, localIdentityPinned: true);
        } else if (track.localIdentityPinned) {
          // A scanner result cannot claim a new pinned identity. Pinning is
          // issued only by a relocation or by this collision allocator.
          resolved = track.copyWith(localIdentityPinned: false);
        }
      }
      refreshed.add(
        (previous != null && LocalAudioFileImport.isStandalone(previous)) ||
                LocalAudioFileImport.isStandalone(track)
            ? LocalAudioFileImport.standalone(resolved)
            : resolved,
      );
    }
    final updatedPaths = {
      for (final track in refreshed)
        if (track.filePath.isNotEmpty) _localPathKey(track.filePath),
    };
    final updatedDocumentIds = {
      for (final track in refreshed)
        if (track.filePath.startsWith('content://')) track.id,
    };
    final next = <MusicTrack>[
      ...refreshed,
      for (final track in existing)
        if ((keepFolderTracks || LocalAudioFileImport.isStandalone(track)) &&
            !updatedPaths.contains(_localPathKey(track.filePath)) &&
            !updatedDocumentIds.contains(track.id))
          track,
    ];
    // An old case-folded identity can now be another selected file's ID.
    // Repair only actual collisions, keeping both files and migrating links
    // from the old row to its own path rather than transferring them by ID.
    for (var pass = 0; pass <= next.length; pass++) {
      final indicesById = <String, int>{};
      var repaired = false;
      var collision = false;
      for (var index = 0; index < next.length; index++) {
        final previous = indicesById[next[index].id];
        if (previous == null) {
          indicesById[next[index].id] = index;
          continue;
        }
        collision = true;
        for (final duplicate in [previous, index]) {
          final track = next[duplicate];
          if (track.filePath.isEmpty ||
              track.filePath.startsWith('content://') ||
              track.localIdentityPinned) {
            continue;
          }
          final stableId = LocalLibraryScanner.stableIdForPath(
            p.normalize(p.absolute(track.filePath)),
          );
          if (track.id == stableId) continue;
          if (reserved.contains(stableId)) {
            final id = _newLocalIdentity(usedIds);
            usedIds.add(id);
            reserved.add(id);
            final corrected = track.copyWith(id: id, localIdentityPinned: true);
            next[duplicate] = LocalAudioFileImport.isStandalone(track)
                ? LocalAudioFileImport.standalone(corrected)
                : corrected;
            repaired = true;
            continue;
          }
          final corrected = track.copyWith(id: stableId);
          next[duplicate] = LocalAudioFileImport.isStandalone(track)
              ? LocalAudioFileImport.standalone(corrected)
              : corrected;
          repaired = true;
        }
      }
      if (!collision) return next;
      if (!repaired) break;
    }
    throw StateError('本地音频身份冲突，请重新扫描后重试');
  }

  static String _newLocalIdentity(Set<String> usedIds) {
    final random = Random.secure();
    while (true) {
      final token = List.generate(
        24,
        (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
      ).join();
      final id = 'local:uid:$token';
      if (!usedIds.contains(id)) return id;
    }
  }

  static LocalAudioImportResult _committedImportResult(
    LocalAudioImportResult staged,
    List<MusicTrack> committed,
  ) {
    final byPath = {
      for (final track in committed) _localPathKey(track.filePath): track,
    };
    return LocalAudioImportResult(
      tracks: [
        for (final track in staged.tracks)
          byPath[_localPathKey(track.filePath)]!,
      ],
      duplicateCount: staged.duplicateCount,
      unsupportedCount: staged.unsupportedCount,
      excludedCount: staged.excludedCount,
      unavailableCount: staged.unavailableCount,
      changedCount: staged.changedCount,
      errorCount: staged.errorCount,
      cancelledCount: staged.cancelledCount,
    );
  }

  static Map<String, String> _localIdMigrations(
    List<MusicTrack> existing,
    List<MusicTrack> next,
  ) {
    final nextByPath = {
      for (final track in next)
        if (track.filePath.isNotEmpty) _localPathKey(track.filePath): track,
    };
    return {
      for (final track in existing)
        if (track.filePath.isNotEmpty)
          if (nextByPath[_localPathKey(track.filePath)] case final replacement?)
            if (replacement.id != track.id) track.id: replacement.id,
    };
  }

  static void _checkLocalScanCancelled(bool Function()? isCancelled) {
    if (isCancelled?.call() ?? false) {
      throw const LocalLibraryScanException(
        '本地扫描已取消，原有音乐库已保留',
        isCancelled: true,
      );
    }
  }

  static String _localPathKey(String path) => LocalPathIdentity.normalize(
    path.isEmpty || path.startsWith('content://')
        ? path
        : p.normalize(p.absolute(path)),
  );

  Future<Set<String>> getFavoriteIds() => _database.getFavoriteIds();

  Future<void> setFavorite(String trackId, bool favorite) =>
      _database.setFavorite(trackId, favorite);

  Future<void> setFavorites(Iterable<String> trackIds, bool favorite) =>
      _database.setFavorites(trackIds, favorite);

  Future<List<MusicPlaylist>> getPlaylists() => _database.getPlaylists();

  Future<int> createPlaylist(String name) => _database.createPlaylist(name);

  Future<int> createPlaylistWithTracks(String name, List<String> trackIds) =>
      _database.createPlaylistWithTracks(name, trackIds);

  Future<void> setPlaylistTrackOrder(int playlistId, List<String> trackIds) =>
      _database.setPlaylistTrackOrder(playlistId, trackIds);

  Future<void> renamePlaylist(int id, String name) =>
      _database.renamePlaylist(id, name);

  Future<void> deletePlaylist(int id) => _database.deletePlaylist(id);

  Future<void> addTrackToPlaylist(int playlistId, String trackId) =>
      _database.addTrackToPlaylist(playlistId, trackId);

  Future<void> addTracksToPlaylist(int playlistId, Iterable<String> trackIds) =>
      _database.addTracksToPlaylist(playlistId, trackIds);

  Future<void> removeTrackFromPlaylist(int playlistId, String trackId) =>
      _database.removeTrackFromPlaylist(playlistId, trackId);

  Future<void> removeTracksFromPlaylist(
    int playlistId,
    Iterable<String> trackIds,
  ) => _database.removeTracksFromPlaylist(playlistId, trackIds);

  Future<void> recordPlayback(
    String trackId, {
    int positionMs = 0,
    bool incrementPlayCount = false,
  }) => _database.recordPlayback(
    trackId,
    positionMs: positionMs,
    incrementPlayCount: incrementPlayCount,
  );

  Future<int> getLastPositionMs(String trackId) =>
      _database.getLastPositionMs(trackId);

  Future<void> removeHistory(String trackId) =>
      _database.removeHistory(trackId);

  Future<void> clearHistory() => _database.clearHistory();

  Future<List<PlayHistoryEntry>> getRecentHistory({int limit = 50}) =>
      _database.getRecentHistory(limit: limit);

  static MusicTrack _preserveCachedCloudMetadata(
    MusicTrack fresh,
    MusicTrack? cached,
  ) {
    if (cached == null) return fresh;
    final sameFile = fresh.sha1.isNotEmpty && cached.sha1.isNotEmpty
        ? fresh.sha1.toLowerCase() == cached.sha1.toLowerCase()
        : fresh.fileSize > 0 &&
              fresh.modifiedAt > 0 &&
              fresh.fileSize == cached.fileSize &&
              fresh.modifiedAt == cached.modifiedAt;
    if (!sameFile || !cached.metadataLoaded) return fresh;
    return fresh.copyWith(
      title: cached.title.isNotEmpty ? cached.title : fresh.title,
      artist: cached.artist.isNotEmpty ? cached.artist : fresh.artist,
      album: cached.album.isNotEmpty ? cached.album : fresh.album,
      albumArtist: cached.albumArtist,
      genre: cached.genre,
      year: cached.year,
      trackNumber: cached.trackNumber,
      discNumber: cached.discNumber,
      duration: cached.duration ?? fresh.duration,
      bitrate: cached.bitrate,
      sampleRate: cached.sampleRate,
      channels: cached.channels,
      lyrics: cached.lyrics,
      coverPath: cached.coverPath,
      artwork: cached.coverPath.isNotEmpty
          ? Uri.file(cached.coverPath)
          : cached.artwork ?? fresh.artwork,
      metadataLoaded: true,
    );
  }
}

final class _IssuedRelocationPlan {
  bool claimed = false;
}
