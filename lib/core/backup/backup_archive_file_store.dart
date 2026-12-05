import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import 'backup_archive.dart';

/// Filesystem storage only. Android document-provider destinations require a
/// separate SAF adapter; a content URI is not a filesystem path or a grant.
final class BackupArchiveFileStore {
  const BackupArchiveFileStore({this._codec = const BackupArchiveCodec()});

  final BackupArchiveCodec _codec;

  /// Writes a complete flushed sibling before a single rename publishes it.
  /// An existing selected backup is never deleted as a fallback for a failed
  /// rename. This is atomic filesystem publication, not a power-loss guarantee
  /// for a directory entry; Dart does not expose portable directory fsync.
  Future<void> write(File destination, BackupArchive archive) async {
    final bytes = _codec.encode(archive);
    File? temporary;
    try {
      final target = File(p.normalize(p.absolute(destination.path)));
      final parent = target.parent;
      if (!await parent.exists()) throw const FileSystemException();
      final random = Random.secure();
      for (var attempt = 0; attempt < 8; attempt++) {
        final suffix = List.generate(
          16,
          (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
        ).join();
        final candidate = File(
          p.join(parent.path, '.${p.basename(target.path)}.$suffix.partial'),
        );
        try {
          await candidate.create(exclusive: true);
          temporary = candidate;
          break;
        } on FileSystemException {
          if (await candidate.exists()) continue;
          rethrow;
        }
      }
      if (temporary == null) throw const FileSystemException();
      await temporary.writeAsBytes(bytes, flush: true);
      await temporary.rename(target.path);
      temporary = null;
    } catch (_) {
      throw const BackupArchiveFileException('备份文件未能保存，请检查目标位置后重试');
    } finally {
      // Only this invocation's exclusive temporary file is eligible for cleanup.
      // A cleanup failure cannot hide the original publication result.
      if (temporary != null) {
        try {
          await temporary.delete();
        } on FileSystemException {
          // An interrupted export may leave an uncommitted .partial sibling.
        }
      }
    }
  }

  /// Bounds allocation even if the selected file grows while being read. The
  /// codec independently validates UTF-8, structure, checksum and all fields.
  Future<BackupArchive> read(File source) async {
    RandomAccessFile? handle;
    try {
      handle = await source.open();
      final length = await handle.length();
      if (length > BackupArchiveCodec.maxArchiveBytes) {
        throw const BackupArchiveFileException('备份文件过大，无法读取');
      }
      final bytes = BytesBuilder(copy: false);
      while (true) {
        final remaining = BackupArchiveCodec.maxArchiveBytes - bytes.length;
        final block = await handle.read(min(64 * 1024, remaining + 1));
        if (block.isEmpty) break;
        if (block.length > remaining) {
          throw const BackupArchiveFileException('备份文件过大，无法读取');
        }
        bytes.add(block);
      }
      return _codec.decode(bytes.takeBytes());
    } on FileSystemException {
      throw const BackupArchiveFileException('备份文件未能读取，请检查文件后重试');
    } finally {
      try {
        await handle?.close();
      } on FileSystemException {
        throw const BackupArchiveFileException('备份文件未能读取，请检查文件后重试');
      }
    }
  }
}

final class BackupArchiveFileException implements Exception {
  const BackupArchiveFileException(this.message);

  final String message;

  @override
  String toString() => message;
}
