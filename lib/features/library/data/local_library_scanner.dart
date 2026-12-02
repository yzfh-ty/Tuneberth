import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../../../core/network/open115_config.dart';
import '../domain/music_track.dart';
import 'local_metadata_reader.dart';

/// Scans local directories for audio files and extracts tags/covers/lyrics.
class LocalLibraryScanner {
  LocalLibraryScanner({required this._metadataReader});

  final LocalMetadataReader _metadataReader;

  static String stableIdForPath(String filePath) {
    final normalized = p.normalize(filePath).toLowerCase();
    final digest = sha1.convert(utf8.encode(normalized)).toString();
    return 'local:$digest';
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
    var scannedFiles = 0;

    for (final folderPath in folders) {
      if (isCancelled?.call() ?? false) break;
      final dir = Directory(folderPath);
      if (!await dir.exists()) continue;

      try {
        await for (final entity in dir.list(
          recursive: true,
          followLinks: false,
        )) {
          if (isCancelled?.call() ?? false) break;
          if (entity is! File) continue;

          final fileName = p.basename(entity.path);
          if (!Open115Config.isAudioFileName(fileName)) continue;

          scannedFiles++;
          final stableId = stableIdForPath(entity.path);
          if (!seenIds.add(stableId)) continue;

          try {
            final stat = await entity.stat();
            final modifiedAt = stat.modified.millisecondsSinceEpoch ~/ 1000;
            final existing = existingById[stableId];
            if (existing != null &&
                existing.fileSize == stat.size &&
                existing.modifiedAt == modifiedAt &&
                existing.metadataLoaded) {
              discovered.add(existing);
            } else {
              final track = await _metadataReader.readTrack(
                file: entity,
                stableId: stableId,
                sourceId: folderPath,
                fileSize: stat.size,
                modifiedAt: modifiedAt,
              );
              discovered.add(track);
            }
          } catch (_) {
            // Skip inaccessible files instead of aborting the whole scan.
          }

          if (scannedFiles % 10 == 0) {
            onProgress?.call(scannedFiles, discovered.length);
          }
        }
      } catch (_) {
        // Ignore directory listing permission errors on individual folders.
      }
    }

    onProgress?.call(scannedFiles, discovered.length);
    return discovered;
  }
}
