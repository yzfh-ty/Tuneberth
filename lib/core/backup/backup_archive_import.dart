import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';

import 'backup_archive.dart';

typedef BackupArchivePicker = Future<BackupArchiveSelection?> Function();

/// A chosen byte source, without paths or provider-specific grant assumptions.
/// The size is only a preflight hint; every streamed byte is counted again.
final class BackupArchiveSelection {
  const BackupArchiveSelection({required this.length, required this.openRead});

  final int? length;
  final Stream<List<int>> Function() openRead;
}

enum BackupArchiveImportFailure { tooLarge, busy, unavailable }

/// Fixed public messages never include local paths, URIs or provider errors.
final class BackupArchiveImportException implements Exception {
  const BackupArchiveImportException(this.reason);

  final BackupArchiveImportFailure reason;

  String get message => switch (reason) {
    BackupArchiveImportFailure.tooLarge => '备份文件过大，无法读取',
    BackupArchiveImportFailure.busy => '文件选择器正在使用，请完成后重试',
    BackupArchiveImportFailure.unavailable => '备份文件未能读取，请重新选择后重试',
  };

  @override
  String toString() => message;
}

/// Selects one archive without mutating the live player or interpreting media
/// references. The host decodes and validates these exact bytes before it
/// retires the current graph. Dismissal returns null.
final class BackupArchiveImporter {
  BackupArchiveImporter({
    BackupArchivePicker? picker,
    MethodChannel? channel,
    bool? isAndroid,
    this.maxBytes = BackupArchiveCodec.maxArchiveBytes,
  }) : _picker = picker ?? (() => _pickDesktop(maxBytes)),
       _channel = channel ?? const MethodChannel(channelName),
       _isAndroid = isAndroid ?? Platform.isAndroid {
    if (maxBytes <= 0 || maxBytes > BackupArchiveCodec.maxArchiveBytes) {
      throw ArgumentError.value(maxBytes, 'maxBytes');
    }
  }

  static const channelName = 'de.tyverse.tuneberth/android_saf_library';
  final BackupArchivePicker _picker;
  final MethodChannel _channel;
  final bool _isAndroid;
  final int maxBytes;
  Future<Uint8List?>? _picking;

  Future<Uint8List?> pickBackupArchive() {
    final existing = _picking;
    if (existing != null) return existing;
    final completion = Completer<Uint8List?>();
    _picking = completion.future;
    completion.future.ignore();
    unawaited(() async {
      try {
        completion.complete(await _pick());
      } catch (error, stack) {
        completion.completeError(error, stack);
      } finally {
        _picking = null;
      }
    }());
    return completion.future;
  }

  Future<Uint8List?> _pick() async {
    try {
      if (_isAndroid) {
        // The native adapter reads the provider stream with the same bound;
        // it neither copies an unbounded document to cache nor saves a grant.
        final value = await _channel.invokeMethod<Object?>(
          'pickBackupArchive',
          {'maxBytes': maxBytes},
        );
        if (value == null) return null;
        if (value is! Uint8List) {
          throw const BackupArchiveImportException(
            BackupArchiveImportFailure.unavailable,
          );
        }
        _checkLength(value.length);
        return Uint8List.fromList(value);
      }
      final selected = await _picker();
      if (selected == null) return null;
      final length = selected.length;
      if (length != null) _checkLength(length);
      final builder = BytesBuilder();
      // Leaving an await-for loop on an error cancels its subscription before
      // this Future reports failure, releasing a filesystem reader as well.
      await for (final chunk in selected.openRead()) {
        if (chunk.length > maxBytes - builder.length) {
          throw const BackupArchiveImportException(
            BackupArchiveImportFailure.tooLarge,
          );
        }
        builder.add(chunk);
      }
      return builder.takeBytes();
    } on BackupArchiveImportException {
      rethrow;
    } on PlatformException catch (error) {
      throw BackupArchiveImportException(switch (error.code) {
        'BACKUP_TOO_LARGE' => BackupArchiveImportFailure.tooLarge,
        'PICKER_BUSY' => BackupArchiveImportFailure.busy,
        _ => BackupArchiveImportFailure.unavailable,
      });
    } catch (_) {
      throw const BackupArchiveImportException(
        BackupArchiveImportFailure.unavailable,
      );
    }
  }

  void _checkLength(int length) {
    if (length > maxBytes) {
      throw const BackupArchiveImportException(
        BackupArchiveImportFailure.tooLarge,
      );
    }
  }

  static Future<BackupArchiveSelection?> _pickDesktop(int limit) async {
    final file = await FilePicker.pickFile(
      dialogTitle: '选择 Tuneberth 备份',
      type: FileType.custom,
      allowedExtensions: const ['tuneberth'],
    );
    if (file == null) return null;
    if (file.uri.scheme != 'file') {
      throw const BackupArchiveImportException(
        BackupArchiveImportFailure.unavailable,
      );
    }
    return BackupArchiveSelection(
      length: file.lengthSync(),
      // Native desktop pickers return XFile paths. Its range bound prevents a
      // growing/unknown file from reading beyond the first excess byte.
      openRead: () => file.xFile.openRead(0, limit + 1),
    );
  }
}

final _archiveImporter = BackupArchiveImporter();

Future<Uint8List?> pickBackupArchive() => _archiveImporter.pickBackupArchive();
