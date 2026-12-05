import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../../../core/network/open115_config.dart';
import '../domain/music_track.dart';
import 'local_audio_file_import.dart';
import 'local_content_hasher.dart';
import 'local_metadata_reader.dart';
import 'local_path_identity.dart';
import 'android_saf_library.dart';

/// An incomplete scan must never be committed as a replacement library.
final class LocalLibraryScanException implements Exception {
  const LocalLibraryScanException(this.message, {this.isCancelled = false});

  final String message;
  final bool isCancelled;

  @override
  String toString() => message;
}

/// Scans local directories for audio files and extracts tags/covers/lyrics.
class LocalLibraryScanner {
  LocalLibraryScanner({
    required this._metadataReader,
    LocalContentHasher contentHasher = const LocalContentHasher(),
    AndroidSafLibrary? safLibrary,
    this.excludedDirectories,
    // Retain the public injection parameter while keeping the field private.
    // ignore: prefer_initializing_formals
  }) : _contentHasher = contentHasher,
       // ignore: prefer_initializing_formals
       _safLibrary = safLibrary;

  final LocalMetadataReader _metadataReader;
  final LocalContentHasher _contentHasher;
  final AndroidSafLibrary? _safLibrary;

  /// Managed downloads must not acquire a second set of local: identities.
  final List<String> Function()? excludedDirectories;

  static String stableIdForPath(String filePath, {bool? windows}) {
    final normalized = LocalPathIdentity.normalize(filePath, windows: windows);
    final digest = sha1.convert(utf8.encode(normalized)).toString();
    return 'local:$digest';
  }

  /// Reads only explicitly selected files, never their parent directories.
  /// These rows are staged; the repository owns their persistence transaction.
  Future<LocalAudioImportResult> scanFiles(
    List<String> paths, {
    Map<String, MusicTrack> existingById = const {},
    bool Function()? isCancelled,
  }) async {
    final tracks = <MusicTrack>[];
    final seenPaths = <String>{};
    final existingByPath = _existingByPath(existingById.values);
    final excluded = await _excludedRoots();
    var duplicates = 0;
    var unsupported = 0;
    var excludedCount = 0;
    var unavailable = 0;
    var changed = 0;
    var errors = 0;
    var cancelled = 0;

    for (var index = 0; index < paths.length; index++) {
      if (isCancelled?.call() ?? false) {
        cancelled += paths.length - index;
        break;
      }
      try {
        final path = _selectedFilePath(paths[index]);
        if (path == null) {
          unsupported++;
          continue;
        }
        final identity = LocalPathIdentity.normalize(path);
        if (!seenPaths.add(identity)) {
          duplicates++;
          continue;
        }
        if (!Open115Config.isAudioFileName(path)) {
          unsupported++;
          continue;
        }
        final file = File(path);
        // Resolve the actual file as well as the selected path: selecting a
        // symlink must not bypass managed-download directory exclusions.
        if (_isExcluded(path, excluded) ||
            _isExcluded(await file.resolveSymbolicLinks(), excluded)) {
          excludedCount++;
          continue;
        }
        final existing = existingByPath[identity];
        final stableId = existing?.localIdentityPinned == true
            ? existing!.id
            : stableIdForPath(path);
        tracks.add(
          await _readFile(
            file,
            stableId: stableId,
            sourceId:
                '${LocalAudioFileImport.standaloneSourceIdPrefix}$stableId',
            existing: existing,
            isCancelled: isCancelled,
          ),
        );
      } on LocalLibraryScanException catch (error) {
        if (!error.isCancelled) rethrow;
        cancelled += paths.length - index;
        break;
      } on _ChangedLocalAudioFileException {
        changed++;
      } on FileSystemException {
        unavailable++;
      } catch (_) {
        // Parser/IO exceptions may include a full private path. Only publish a
        // category, and continue importing the remaining explicit selection.
        errors++;
      }
    }
    return LocalAudioImportResult(
      tracks: tracks,
      duplicateCount: duplicates,
      unsupportedCount: unsupported,
      excludedCount: excludedCount,
      unavailableCount: unavailable,
      changedCount: changed,
      errorCount: errors,
      cancelledCount: cancelled,
    );
  }

  /// Accepts metadata already read by a platform document picker with durable
  /// read permission. The caller must keep temporary grants out of this API.
  /// Filesystem rows still pass through the normal hash/tag/change checks.
  Future<LocalAudioImportResult> prepareImportedTracks(
    List<MusicTrack> tracks, {
    Map<String, MusicTrack> existingById = const {},
    bool Function()? isCancelled,
  }) async {
    if (tracks.any(
      (track) => track.sourceType != MusicSourceType.local || track.isTemporary,
    )) {
      throw ArgumentError('单文件导入只能包含有持久读取权限的本地音频');
    }
    final imported = <MusicTrack>[];
    final seenPaths = <String>{};
    final seenDocumentIds = <String>{};
    var result = LocalAudioImportResult();
    var duplicates = 0;
    var unsupported = 0;
    var cancelled = 0;
    for (var index = 0; index < tracks.length; index++) {
      if (isCancelled?.call() ?? false) {
        cancelled += tracks.length - index;
        break;
      }
      final track = tracks[index];
      if (track.filePath.startsWith('content://')) {
        final uri = Uri.tryParse(track.filePath);
        if (uri == null ||
            uri.authority.isEmpty ||
            !track.id.startsWith('local:') ||
            !Open115Config.isAudioFileName(track.fileName, track.extension)) {
          unsupported++;
          continue;
        }
        if (!seenPaths.add(track.filePath) || !seenDocumentIds.add(track.id)) {
          duplicates++;
          continue;
        }
        imported.add(LocalAudioFileImport.standalone(track));
      } else {
        final path = _selectedFilePath(track.filePath);
        if (path != null && !seenPaths.add(LocalPathIdentity.normalize(path))) {
          duplicates++;
          continue;
        }
        final selected = await scanFiles(
          [track.filePath],
          existingById: existingById,
          isCancelled: isCancelled,
        );
        imported.addAll(selected.tracks);
        result = LocalAudioImportResult(
          duplicateCount: result.duplicateCount + selected.duplicateCount,
          unsupportedCount: result.unsupportedCount + selected.unsupportedCount,
          excludedCount: result.excludedCount + selected.excludedCount,
          unavailableCount: result.unavailableCount + selected.unavailableCount,
          changedCount: result.changedCount + selected.changedCount,
          errorCount: result.errorCount + selected.errorCount,
          cancelledCount: result.cancelledCount + selected.cancelledCount,
        );
      }
    }
    return LocalAudioImportResult(
      tracks: imported,
      duplicateCount: result.duplicateCount + duplicates,
      unsupportedCount: result.unsupportedCount + unsupported,
      excludedCount: result.excludedCount,
      unavailableCount: result.unavailableCount,
      changedCount: result.changedCount,
      errorCount: result.errorCount,
      cancelledCount: result.cancelledCount + cancelled,
    );
  }

  /// Scans all [folders], reusing unchanged rows from [existingById].
  Future<List<MusicTrack>> scanFolders(
    List<String> folders, {
    Map<String, MusicTrack> existingById = const {},
    void Function(int scannedFiles, int totalFound)? onProgress,
    bool Function()? isCancelled,
  }) async {
    final discovered = <MusicTrack>[];
    final seenIds = <String>{};
    final existingByPath = _existingByPath(existingById.values);
    var scannedFiles = 0;
    final excluded = await _excludedRoots();
    bool isExcluded(String path) => _isExcluded(path, excluded);

    for (final folderPath in folders) {
      _checkCancelled(isCancelled);
      if (folderPath.startsWith('content://')) {
        final saf = _safLibrary;
        if (saf == null) {
          throw const LocalLibraryScanException('此平台无法读取 Android 授权目录');
        }
        try {
          final baseCount = scannedFiles;
          final tracks = await saf.scanTree(
            Uri.parse(folderPath),
            existingTracks: existingById.values,
            isCancelled: isCancelled,
            onProgress: (scanned, found) => onProgress?.call(
              baseCount + scanned,
              discovered.length + found,
            ),
          );
          scannedFiles += tracks.length;
          for (final track in tracks) {
            if (seenIds.add(track.id)) discovered.add(track);
          }
        } on AndroidSafException catch (error) {
          throw LocalLibraryScanException(
            error.needsAuthorization
                ? '文件夹授权已失效，请在设置中重新授权：$folderPath'
                : error.message,
            isCancelled: error.isCancelled,
          );
        }
        continue;
      }
      final dir = Directory(p.normalize(p.absolute(folderPath)));
      if (!await dir.exists()) {
        throw FileSystemException('本地音乐文件夹不存在或无法访问', folderPath);
      }
      final canonicalRoot = await dir.resolveSymbolicLinks();
      if (isExcluded(canonicalRoot)) continue;

      await for (final entity in _unmanagedFiles(
        dir,
        isExcluded: (path) =>
            isExcluded(p.join(canonicalRoot, p.relative(path, from: dir.path))),
        isCancelled: isCancelled,
      )) {
        _checkCancelled(isCancelled);
        if (entity is! File) continue;

        final fileName = p.basename(entity.path);
        if (!Open115Config.isAudioFileName(fileName)) continue;

        scannedFiles++;
        final existing =
            existingByPath[LocalPathIdentity.normalize(entity.path)];
        final stableId = existing?.localIdentityPinned == true
            ? existing!.id
            : stableIdForPath(entity.path);
        // Distinct paths can temporarily share a historical path-derived ID
        // after a pinned song moves away. The repository resolves that
        // collision before committing; never discard either file here.
        if (!seenIds.add('path:${LocalPathIdentity.normalize(entity.path)}')) {
          continue;
        }

        // Match old, incorrectly case-folded IDs by their actual path. A legacy
        // ID can now belong to a different lowercase sibling, so never reuse a
        // row solely because that old ID happens to equal the new ID.
        discovered.add(
          await _readFile(
            entity,
            stableId: stableId,
            sourceId:
                existing != null && LocalAudioFileImport.isStandalone(existing)
                ? existing.sourceId
                : folderPath,
            existing: existing,
            isCancelled: isCancelled,
          ),
        );

        if (scannedFiles % 10 == 0) {
          onProgress?.call(scannedFiles, discovered.length);
        }
      }
    }

    onProgress?.call(scannedFiles, discovered.length);
    _checkCancelled(isCancelled);
    return discovered;
  }

  /// Strict, uncached validation for a directory rebind. Unlike an ordinary
  /// library scan this rejects links and managed-directory overlap rather than
  /// silently skipping them, and hashes every target file in full.
  Future<List<MusicTrack>> scanRelocationFolder(
    String root, {
    bool Function()? isCancelled,
    void Function(int checked, int total)? onProgress,
  }) async {
    final canonicalRoot = await validateRelocationRoot(
      root,
      isCancelled: isCancelled,
    );
    final directory = Directory(p.normalize(p.absolute(root)));
    final rootKey = LocalPathIdentity.normalize(canonicalRoot);
    final files = <File>[];
    final pending = <Directory>[directory];
    while (pending.isNotEmpty) {
      _checkCancelled(isCancelled);
      final current = pending.removeLast();
      await _validateRelocationPath(current, rootKey);
      await for (final entity in current.list(followLinks: false)) {
        _checkCancelled(isCancelled);
        if (entity is Link) {
          throw const LocalLibraryScanException('目标目录包含符号链接，无法安全重新定位');
        }
        await _validateRelocationPath(entity, rootKey);
        if (entity is Directory) {
          pending.add(entity);
        } else if (entity is File &&
            Open115Config.isAudioFileName(entity.path)) {
          files.add(entity);
        }
      }
    }
    final tracks = <MusicTrack>[];
    onProgress?.call(0, files.length);
    for (final file in files) {
      _checkCancelled(isCancelled);
      await _validateRelocationPath(file, rootKey);
      tracks.add(
        await _readFile(
          file,
          stableId: stableIdForPath(file.path),
          sourceId: canonicalRoot,
          isCancelled: isCancelled,
        ),
      );
      await _validateRelocationPath(file, rootKey);
      onProgress?.call(tracks.length, files.length);
    }
    await _validateRelocationPath(directory, rootKey);
    _checkCancelled(isCancelled);
    return tracks;
  }

  /// Rechecks mutable directory aliases and managed-download exclusions without
  /// walking or hashing the audio files, so it can run at the write boundary.
  Future<String> validateRelocationRoot(
    String root, {
    bool Function()? isCancelled,
  }) async {
    _checkCancelled(isCancelled);
    final directory = Directory(p.normalize(p.absolute(root)));
    if (await FileSystemEntity.type(directory.path, followLinks: false) !=
        FileSystemEntityType.directory) {
      throw const LocalLibraryScanException('目标音乐文件夹不存在或不是普通目录');
    }
    final canonicalRoot = await directory.resolveSymbolicLinks();
    if (!LocalPathIdentity.samePath(directory.path, canonicalRoot)) {
      throw const LocalLibraryScanException('目标目录包含符号链接，请选择真实目录');
    }
    final excluded = await _excludedRoots();
    final rootKey = LocalPathIdentity.normalize(canonicalRoot);
    if (excluded.any(
      (path) =>
          path == rootKey ||
          p.isWithin(path, rootKey) ||
          p.isWithin(rootKey, path),
    )) {
      throw const LocalLibraryScanException('目标目录与托管离线目录重叠，请选择其他目录');
    }
    _checkCancelled(isCancelled);
    return canonicalRoot;
  }

  static Future<void> _validateRelocationPath(
    FileSystemEntity entity,
    String rootKey,
  ) async {
    if (await FileSystemEntity.type(entity.path, followLinks: false) ==
        FileSystemEntityType.link) {
      throw const LocalLibraryScanException('目标目录包含符号链接，无法安全重新定位');
    }
    final canonical = LocalPathIdentity.normalize(
      await entity.resolveSymbolicLinks(),
    );
    final lexical = LocalPathIdentity.normalize(
      p.normalize(p.absolute(entity.path)),
    );
    if (canonical != lexical ||
        (canonical != rootKey && !p.isWithin(rootKey, canonical))) {
      throw const LocalLibraryScanException('目标文件已离开所选目录，请重新核对');
    }
  }

  Future<MusicTrack> _readFile(
    File file, {
    required String stableId,
    required String sourceId,
    MusicTrack? existing,
    bool Function()? isCancelled,
  }) async {
    _checkCancelled(isCancelled);
    final stat = await file.stat();
    if (stat.type != FileSystemEntityType.file) {
      throw FileSystemException('本地音频文件已移除或无法访问', file.path);
    }
    final fileModifiedMicros = stat.modified.microsecondsSinceEpoch;
    final unchanged =
        existing != null &&
        existing.fileSize == stat.size &&
        existing.fileModifiedMicros > 0 &&
        existing.fileModifiedMicros == fileModifiedMicros;
    final digest = unchanged && existing.sha1.trim().isNotEmpty
        ? existing.sha1
        : await _contentHasher.hashFile(
            file,
            checkCancelled: () => _checkCancelled(isCancelled),
          );
    _checkCancelled(isCancelled);
    final MusicTrack track;
    if (unchanged && existing.metadataLoaded) {
      track = await _metadataReader.refreshLyrics(
        file: file,
        cached: existing.copyWith(
          id: stableId,
          sourceId: sourceId,
          filePath: file.path,
          sha1: digest,
          fileModifiedMicros: fileModifiedMicros,
        ),
      );
    } else {
      track =
          (await _metadataReader.readTrack(
            file: file,
            stableId: stableId,
            sourceId: sourceId,
            fileSize: stat.size,
            modifiedAt: stat.modified.millisecondsSinceEpoch ~/ 1000,
            sha1Digest: digest,
          )).copyWith(
            fileModifiedMicros: fileModifiedMicros,
            localIdentityPinned: existing?.localIdentityPinned ?? false,
          );
    }
    final finalStat = await file.stat();
    if (finalStat.type != FileSystemEntityType.file ||
        finalStat.size != stat.size ||
        finalStat.modified != stat.modified) {
      throw _ChangedLocalAudioFileException(file.path);
    }
    _checkCancelled(isCancelled);
    return track;
  }

  Future<List<String>> _excludedRoots() async {
    final excluded = <String>[];
    for (final path in excludedDirectories?.call() ?? const <String>[]) {
      final directory = Directory(path);
      final canonical = await directory.exists()
          ? await directory.resolveSymbolicLinks()
          : p.normalize(p.absolute(path));
      excluded.add(LocalPathIdentity.normalize(canonical));
    }
    return excluded;
  }

  static bool _isExcluded(String path, List<String> excluded) {
    final normalized = LocalPathIdentity.normalize(path);
    return excluded.any(
      (root) => root == normalized || p.isWithin(root, normalized),
    );
  }

  static Map<String, MusicTrack> _existingByPath(Iterable<MusicTrack> tracks) =>
      {
        for (final track in tracks)
          if (track.filePath.isNotEmpty)
            LocalPathIdentity.normalize(
              track.filePath.startsWith('content://')
                  ? track.filePath
                  : p.normalize(p.absolute(track.filePath)),
            ): track,
      };

  static String? _selectedFilePath(String input) {
    if (input.trim().isEmpty) return null;
    final uri = Uri.tryParse(input);
    if (uri != null && uri.scheme.toLowerCase() == 'file') {
      if (uri.hasQuery || uri.hasFragment) return null;
      try {
        return p.normalize(File.fromUri(uri).absolute.path);
      } on ArgumentError {
        return null;
      }
    }
    if (uri != null && uri.hasScheme && !p.isAbsolute(input)) return null;
    return p.normalize(File(input).absolute.path);
  }

  static void _checkCancelled(bool Function()? isCancelled) {
    if (isCancelled?.call() ?? false) {
      throw const LocalLibraryScanException(
        '本地扫描已取消，原有音乐库已保留',
        isCancelled: true,
      );
    }
  }

  static Stream<FileSystemEntity> _unmanagedFiles(
    Directory root, {
    required bool Function(String) isExcluded,
    bool Function()? isCancelled,
  }) async* {
    final pending = <Directory>[root];
    while (pending.isNotEmpty) {
      _checkCancelled(isCancelled);
      final directory = pending.removeLast();
      if (isExcluded(directory.path)) continue;
      await for (final entity in directory.list(followLinks: false)) {
        _checkCancelled(isCancelled);
        if (isExcluded(entity.path)) continue;
        if (entity is Directory) {
          pending.add(entity);
        } else if (entity is File) {
          yield entity;
        }
      }
    }
  }
}

final class _ChangedLocalAudioFileException extends FileSystemException {
  _ChangedLocalAudioFileException(String path)
    : super('扫描期间音频文件发生变化，请重新扫描', path);
}
