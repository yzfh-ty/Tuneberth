import 'music_database_snapshot.dart';

/// Internal validated input to one SQLite merge. The public restore service
/// validates the complete archive and issues a preview before constructing it.
final class BackupRestoreDatabaseRequest {
  const BackupRestoreDatabaseRequest({
    required this.archiveDigest,
    required this.sourceLibraryId,
    required this.incoming,
    required this.expectedCatalogRevision,
    required this.expectedLocalRevision,
    required this.preferencesPayload,
  });

  final String archiveDigest;
  final String sourceLibraryId;
  final MusicDatabaseBackupSnapshot incoming;
  final int expectedCatalogRevision;
  final int expectedLocalRevision;
  final String preferencesPayload;
}

final class BackupRestoreReceipt {
  const BackupRestoreReceipt({
    required this.archiveDigest,
    required this.preferencesPending,
    required this.addedTracks,
    required this.addedPlaylists,
    required this.catalogRevision,
  });

  final String archiveDigest;
  final bool preferencesPending;
  final int addedTracks;
  final int addedPlaylists;
  final int catalogRevision;
}

final class BackupRestoreJournal {
  const BackupRestoreJournal({
    required this.receipt,
    required this.preferencesPayload,
  });

  final BackupRestoreReceipt receipt;
  final String preferencesPayload;
}

final class BackupRestoreException implements Exception {
  const BackupRestoreException(this.message, {this.stale = false});

  final String message;
  final bool stale;

  @override
  String toString() => message;
}
