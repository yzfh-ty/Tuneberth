import 'music_database_snapshot.dart';
import '../../features/library/domain/library_catalog_snapshot.dart';
import '../../features/library/domain/local_folder_relocation.dart';
import '../../features/library/domain/music_track.dart';
import '../backup/backup_restore_identity.dart';

/// Pure catalog/local-source hydration captured under the exact live fence.
final class MusicDatabasePreparationSnapshot {
  MusicDatabasePreparationSnapshot({
    required this.catalog,
    required this.local,
    Map<String, RestoredTrackReference> trackReferences = const {},
  }) : trackReferences = Map.unmodifiable(trackReferences);

  final LibraryCatalogSnapshot catalog;
  final LocalLibrarySnapshot local;
  final Map<String, RestoredTrackReference> trackReferences;
}

/// One ordinary-startup SQLite snapshot. References preserve known missing
/// queue entries without adding pretend media rows to the library catalog.
final class MusicDatabaseSessionSnapshot {
  MusicDatabaseSessionSnapshot({
    required Iterable<MusicTrack> tracks,
    Map<String, RestoredTrackReference> trackReferences = const {},
  }) : tracks = List.unmodifiable(tracks),
       trackReferences = Map.unmodifiable(trackReferences);

  final List<MusicTrack> tracks;
  final Map<String, RestoredTrackReference> trackReferences;
}

/// A bounded durable replay ledger is never silently evicted: old acquire
/// nonces must not become fresh capabilities after another lease is released.
const backupRestoreMaintenanceNonceLimit = 4096;

/// Process/connection-bound authority for one drained restore maintenance slot.
/// These values are local capabilities, never archive provenance or credentials.
final class BackupRestoreMaintenanceLease {
  const BackupRestoreMaintenanceLease({
    required this.bootId,
    required this.connectionId,
    required this.generation,
    required this.token,
    required this.nonce,
  });

  final String bootId;
  final String connectionId;
  final int generation;
  final String token;
  final String nonce;

  void validate() {
    final identifier = RegExp(r'^[A-Za-z0-9_.:-]{1,128}$');
    if (!identifier.hasMatch(bootId) ||
        !identifier.hasMatch(connectionId) ||
        !identifier.hasMatch(nonce) ||
        generation <= 0 ||
        generation > 0x7fffffffffffffff ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(token)) {
      throw const BackupRestoreException('恢复维护凭据无效');
    }
  }

  Map<String, Object?> toJson() {
    validate();
    return {
      'bootId': bootId,
      'connectionId': connectionId,
      'generation': generation,
      'token': token,
      'nonce': nonce,
    };
  }

  static BackupRestoreMaintenanceLease fromJson(Object? value) {
    if (value is! Map ||
        value.length != 5 ||
        !value.keys.toSet().containsAll({
          'bootId',
          'connectionId',
          'generation',
          'token',
          'nonce',
        }) ||
        value['bootId'] is! String ||
        value['connectionId'] is! String ||
        value['generation'] is! int ||
        value['token'] is! String ||
        value['nonce'] is! String) {
      throw const BackupRestoreException('恢复维护凭据无效');
    }
    final lease = BackupRestoreMaintenanceLease(
      bootId: value['bootId'] as String,
      connectionId: value['connectionId'] as String,
      generation: value['generation'] as int,
      token: value['token'] as String,
      nonce: value['nonce'] as String,
    );
    lease.validate();
    return lease;
  }

  @override
  bool operator ==(Object other) =>
      other is BackupRestoreMaintenanceLease &&
      bootId == other.bootId &&
      connectionId == other.connectionId &&
      generation == other.generation &&
      token == other.token &&
      nonce == other.nonce;

  @override
  int get hashCode =>
      Object.hash(bootId, connectionId, generation, token, nonce);

  @override
  String toString() => 'BackupRestoreMaintenanceLease(generation: $generation)';
}

/// One atomic projection. A pending restore remains blocked after its old
/// connection releases, until a new lease confirms the same preference target.
final class BackupRestoreMaintenanceState {
  const BackupRestoreMaintenanceState({this.activeLease, this.pendingDigest});

  final BackupRestoreMaintenanceLease? activeLease;
  final String? pendingDigest;
  bool get blocked => activeLease != null || pendingDigest != null;
}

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
    required this.maintenanceLease,
    this.trackReferences = const {},
  });

  final String archiveDigest;
  final String sourceLibraryId;
  final MusicDatabaseBackupSnapshot incoming;
  final int expectedCatalogRevision;
  final int expectedLocalRevision;
  final String preferencesPayload;
  final BackupRestoreMaintenanceLease maintenanceLease;
  final Map<String, RestoredTrackReference> trackReferences;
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
