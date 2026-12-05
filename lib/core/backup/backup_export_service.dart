import 'dart:io';

import '../storage/app_preferences.dart';
import '../storage/music_database.dart';
import 'backup_archive.dart';
import 'backup_archive_file_store.dart';

/// Captures a common durable database/settings state, not uncommitted player
/// runtime state. Encoding and file I/O happen after releasing the preference
/// queue so a slow destination cannot hold up ordinary playback settings.
final class BackupExportService {
  BackupExportService({
    required this._database,
    required this._preferences,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  final MusicDatabase _database;
  final AppPreferences _preferences;
  final DateTime Function() _clock;

  Future<void> exportTo(
    File destination, {
    BackupArchiveFileStore fileStore = const BackupArchiveFileStore(),
  }) async {
    final archive = await capture();
    await fileStore.write(destination, archive);
  }

  Future<BackupArchive> capture() async {
    // Immutable for the life of this database. Restoration must never replace
    // the destination's own origin with an archive's source identity.
    final libraryId = await _database.getBackupLibraryId();
    return _preferences.withExportSnapshot((preferences) async {
      // The maintenance check and rows belong to the same SQLite snapshot;
      // checking separately could admit an export after another engine starts
      // restoring, producing old preferences with newly merged library rows.
      final database = await _database.getBackupSnapshot(
        requireNoRestoreMaintenance: true,
      );
      return BackupArchive(
        sourceLibraryId: libraryId,
        createdAtMillis: _clock().millisecondsSinceEpoch,
        database: database,
        preferences: preferences,
      );
    });
  }
}
