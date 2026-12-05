import 'dart:io';

import 'package:path/path.dart' as p;

/// A lifetime lock shared by migration and the download manager. The lock inode
/// is never replaced or deleted, including when ownership passes to a manager.
final class OfflineDirectoryLease {
  OfflineDirectoryLease._(this.directory, this.canonicalPath, this._file);

  static final _owners = <String>{};
  final Directory directory;
  final String canonicalPath;
  final RandomAccessFile _file;
  bool _released = false;

  bool get isReleased => _released;

  static String pathKey(String path) =>
      Platform.isWindows ? p.normalize(path).toLowerCase() : p.normalize(path);

  /// Reject links in every existing path component, not just the final one.
  /// Missing directories are permitted only for explicit initial preparation.
  static Future<String> canonicalize(
    Directory directory, {
    bool allowMissing = false,
  }) async {
    if (directory.path.trim().isEmpty ||
        directory.path.contains('\u0000') ||
        directory.path.startsWith('content:')) {
      throw const FileSystemException('请选择原生文件系统中的专用离线目录');
    }
    final absolute = p.normalize(p.absolute(directory.path));
    if (pathKey(absolute) == pathKey(p.rootPrefix(absolute))) {
      throw const FileSystemException('不能将磁盘根目录用作离线目录');
    }
    final chain = <String>[];
    var current = absolute;
    while (true) {
      chain.add(current);
      final parent = p.dirname(current);
      if (parent == current) break;
      current = parent;
    }
    for (final component in chain.reversed) {
      final type = await FileSystemEntity.type(component, followLinks: false);
      if (type == FileSystemEntityType.link ||
          (type != FileSystemEntityType.directory &&
              type != FileSystemEntityType.notFound)) {
        throw FileSystemException('离线目录路径不能包含符号链接或普通文件', component);
      }
      if (type == FileSystemEntityType.notFound && !allowMissing) {
        throw FileSystemException('离线目录当前不可用，请重新连接原存储位置后重试', absolute);
      }
    }
    if (await directory.exists()) {
      return p.normalize(await directory.resolveSymbolicLinks());
    }
    // Resolve the existing ancestor so casing and aliases cannot bypass the
    // containment check even while the final dedicated directory is missing.
    current = absolute;
    final missing = <String>[];
    while (!await Directory(current).exists()) {
      final parent = p.dirname(current);
      if (parent == current) {
        throw const FileSystemException('目标磁盘当前不可用，请连接存储后重试');
      }
      missing.add(p.basename(current));
      current = parent;
    }
    return p.normalize(
      p.joinAll([
        await Directory(current).resolveSymbolicLinks(),
        ...missing.reversed,
      ]),
    );
  }

  static Future<OfflineDirectoryLease> acquire(
    Directory directory, {
    bool create = false,
  }) async {
    var canonical = await canonicalize(directory, allowMissing: create);
    if (create) await Directory(canonical).create(recursive: true);
    canonical = await canonicalize(Directory(canonical));
    final key = pathKey(canonical);
    if (!_owners.add(key)) {
      throw StateError('另一个 Tuneberth 实例正在使用离线目录');
    }
    RandomAccessFile? handle;
    try {
      final lock = File(p.join(canonical, '.lock'));
      final type = await FileSystemEntity.type(lock.path, followLinks: false);
      if (type != FileSystemEntityType.notFound &&
          type != FileSystemEntityType.file) {
        throw const FileSystemException('离线目录锁文件不安全');
      }
      handle = await lock.open(mode: FileMode.append);
      await handle.lock(FileLock.exclusive);
      return OfflineDirectoryLease._(Directory(canonical), canonical, handle);
    } catch (_) {
      await handle?.close();
      _owners.remove(key);
      rethrow;
    }
  }

  Future<void> release() async {
    if (_released) return;
    _released = true;
    try {
      await _file.unlock();
    } finally {
      try {
        await _file.close();
      } finally {
        _owners.remove(pathKey(canonicalPath));
      }
    }
  }
}
