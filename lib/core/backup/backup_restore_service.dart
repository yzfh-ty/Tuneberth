import 'dart:math';

import 'package:crypto/crypto.dart';

import '../storage/app_preferences.dart';
import '../storage/app_preferences_snapshot.dart';
import '../storage/music_database.dart';
import '../storage/music_database_restore.dart';
import 'backup_archive.dart';
import 'backup_restore_identity.dart';

export '../storage/music_database_restore.dart'
    show
        BackupRestoreException,
        BackupRestoreReceipt,
        BackupRestoreMaintenanceLease,
        BackupRestoreMaintenanceState;

/// A read-only, single-use preview issued by one [BackupRestoreService].
///
/// Imported rows always require a new source association. Counts describe the
/// archive, not permission to access the old device's files or cloud account.
final class BackupRestorePreview {
  BackupRestorePreview._({
    required this._owner,
    required this._archive,
    required this.archiveDigest,
    required this.expectedCatalogRevision,
    required this.expectedLocalRevision,
    required this._destinationPreferences,
    required this._targetPreferences,
    required Map<String, RestoredTrackReference> trackReferences,
    required this.alreadyApplied,
  }) : _trackReferences = Map.unmodifiable(trackReferences);

  final Object _owner;
  final BackupArchive _archive;
  final String _destinationPreferences;
  final String _targetPreferences;
  final Map<String, RestoredTrackReference> _trackReferences;
  bool _claimed = false;

  final String archiveDigest;
  final int expectedCatalogRevision;
  final int expectedLocalRevision;
  final bool alreadyApplied;

  int get createdAtMillis => _archive.createdAtMillis;
  int get trackCount => _archive.database.tracks.length;
  int get playlistCount => _archive.database.playlists.length;
  int get favoriteCount => _archive.database.favorites.length;
  int get historyCount => _archive.database.history.length;
  int get sessionEntryCount =>
      _archive.preferences.playbackSession?.queueIds.length ?? 0;

  /// Compare the exact destination frozen in each preview's common settings
  /// queue slot. A separate preference read could silently accept a change
  /// that happened after the user-visible final preview was captured.
  bool hasSameDestinationAs(BackupRestorePreview other) =>
      identical(_owner, other._owner) &&
      expectedCatalogRevision == other.expectedCatalogRevision &&
      expectedLocalRevision == other.expectedLocalRevision &&
      _destinationPreferences == other._destinationPreferences;
}

/// Coordinates a durable SQLite merge with deterministic preference recovery.
///
/// Callers must first drain the player's session/history/settings writers and
/// keep controllers unavailable until this operation or recovery completes.
/// SQLite additionally fences other connections from maintenance acquisition
/// until explicit release, including after the preference journal completes.
/// A platform write failure leaves the stored target intact; startup recovery
/// applies that target before exposing ordinary app controllers.
final class BackupRestoreService {
  BackupRestoreService({
    required this._database,
    required this._preferences,
    this._maintenanceLease,
  });

  final MusicDatabase _database;
  final AppPreferences _preferences;
  // A runtime host keeps this externally acquired lease across graph rebuild.
  // A standalone caller already owns/drains its writers and gets a temporary
  // lease for this operation. Neither path infers orphan ownership from time,
  // process IDs, or an old boot ID.
  final BackupRestoreMaintenanceLease? _maintenanceLease;
  BackupRestoreMaintenanceLease? _ownedMaintenance;
  String? _acquisitionNonce;
  final String _connectionId = 'restore-service:${_randomIdentity()}';
  static final String _processBootId = 'restore-service:${_randomIdentity()}';
  final Object _identity = Object();
  static const _codec = BackupArchiveCodec();
  bool _active = false;

  /// Strictly validates and freezes the complete archive without writing.
  /// The same settings queue slot covers the destination database snapshot.
  Future<BackupRestorePreview> preview(BackupArchive archive) async {
    final bytes = _codec.encode(archive);
    final frozen = _codec.decode(bytes);
    var digest = sha256.convert(bytes).toString();
    final legacyBytes = _codec.legacyVersionBytes(frozen);
    final references = _archiveReferences(frozen);
    try {
      return await _preferences.withExportSnapshot((destination) async {
        final database = await _database.getBackupSnapshot();
        var receipt = await _database.getBackupRestoreReceipt(digest);
        for (final bytes in legacyBytes) {
          if (receipt != null) break;
          final legacyDigest = sha256.convert(bytes).toString();
          receipt = await _database.getBackupRestoreReceipt(legacyDigest);
          if (receipt != null) digest = legacyDigest;
        }
        // A completed import is a no-op even if the user subsequently changed
        // settings. A pending import must retain its already committed target.
        final String target;
        if (receipt == null) {
          target = BackupArchiveCodec.encodePreferences(
            _targetPreferences(frozen, destination, references),
          );
        } else if (!receipt.preferencesPending) {
          target = BackupArchiveCodec.encodePreferences(destination);
        } else {
          final journal = await _database.getPendingBackupRestore();
          if (journal == null || journal.receipt.archiveDigest != digest) {
            throw const BackupRestoreException('恢复状态无法确认，请重新启动应用后重试');
          }
          BackupArchiveCodec.decodePreferences(journal.preferencesPayload);
          target = journal.preferencesPayload;
        }
        return BackupRestorePreview._(
          owner: _identity,
          archive: frozen,
          archiveDigest: digest,
          expectedCatalogRevision: database.catalogRevision,
          expectedLocalRevision: database.localRevision,
          destinationPreferences: BackupArchiveCodec.encodePreferences(
            destination,
          ),
          targetPreferences: target,
          trackReferences: references,
          alreadyApplied: receipt != null && !receipt.preferencesPending,
        );
      });
    } on BackupRestoreException {
      rethrow;
    } on BackupArchiveException {
      rethrow;
    } catch (_) {
      throw const BackupRestoreException('无法预览备份，请确认数据可读取后重试');
    }
  }

  /// Consumes a preview once. A changed destination requires a fresh preview;
  /// accepted database mutations are never blindly replayed after a lost ACK.
  Future<BackupRestoreReceipt> apply(BackupRestorePreview preview) async {
    if (!identical(preview._owner, _identity) || preview._claimed) {
      throw const BackupRestoreException('恢复预览已失效，请重新选择备份');
    }
    _beginOperation();
    preview._claimed = true;
    try {
      final completed = await _database.getBackupRestoreReceipt(
        preview.archiveDigest,
      );
      if (completed != null && !completed.preferencesPending) {
        if (_ownedMaintenance != null) {
          await _releaseOwnedMaintenance();
        }
        return completed;
      }
      return await _withMaintenance(
        (lease) => _preferences.withRestoreAccess((access) async {
          final previous = await _database.getBackupRestoreReceipt(
            preview.archiveDigest,
          );
          if (previous != null) {
            if (!previous.preferencesPending) return previous;
            return _resumeJournal(access, preview.archiveDigest, lease);
          }
          if (await _database.getPendingBackupRestore() != null) {
            throw const BackupRestoreException('请先完成上次备份恢复，再导入其他备份');
          }
          final current = BackupArchiveCodec.encodePreferences(
            access.snapshot(),
          );
          if (current != preview._destinationPreferences) {
            throw const BackupRestoreException('设置已发生变化，请重新预览备份', stale: true);
          }
          BackupRestoreReceipt receipt;
          try {
            receipt = await _database.commitBackupRestore(
              BackupRestoreDatabaseRequest(
                maintenanceLease: lease,
                archiveDigest: preview.archiveDigest,
                sourceLibraryId: preview._archive.sourceLibraryId,
                incoming: preview._archive.database,
                expectedCatalogRevision: preview.expectedCatalogRevision,
                expectedLocalRevision: preview.expectedLocalRevision,
                preferencesPayload: preview._targetPreferences,
                trackReferences: preview._trackReferences,
              ),
            );
          } catch (error) {
            // COMMIT may have succeeded even when its response was lost. Query
            // the durable identity, never run the merge a second time here.
            final confirmed = await _database.getBackupRestoreReceipt(
              preview.archiveDigest,
            );
            if (confirmed == null) {
              if (error is BackupRestoreException) rethrow;
              throw const BackupRestoreException('备份恢复未完成，请重新预览后重试');
            }
            receipt = confirmed;
          }
          if (!receipt.preferencesPending) return receipt;
          return _resumeJournal(access, preview.archiveDigest, lease);
        }),
      );
    } on BackupRestoreException {
      rethrow;
    } catch (_) {
      throw const BackupRestoreException('备份恢复尚未完成，请重试恢复');
    } finally {
      _active = false;
    }
  }

  /// Runs before controllers, the player and settings writers are created.
  /// Replays only final preference assignments, never the database merge.
  Future<BackupRestoreReceipt?> recoverPending() async {
    _beginOperation();
    try {
      // Ordinary startup with no pending restore must not consume durable
      // maintenance identities or manufacture a maintenance interval.
      final state = await _database.getBackupRestoreMaintenance();
      if (state.pendingDigest == null) {
        final attempted = _acquisitionNonce;
        final active = state.activeLease;
        if (attempted != null &&
            active != null &&
            active.bootId == _processBootId &&
            active.connectionId == _connectionId &&
            active.nonce == attempted) {
          _ownedMaintenance = active;
          _acquisitionNonce = null;
        }
        if (_ownedMaintenance != null) {
          await _releaseOwnedMaintenance();
          return null;
        }
        final external = _maintenanceLease;
        if (external != null) {
          await _database.requireBackupRestoreMaintenance(external);
        } else if (state.activeLease != null) {
          throw const BackupRestoreException('恢复维护尚未结束，请先由原维护连接完成或释放');
        }
        return null;
      }
      return await _withMaintenance(
        (lease) => _preferences.withRestoreAccess((access) async {
          final pending = await _database.getPendingBackupRestore();
          if (pending == null) return null;
          return _applyJournal(access, pending, lease);
        }),
      );
    } on BackupRestoreException {
      rethrow;
    } catch (_) {
      throw const BackupRestoreException('上次备份恢复尚未完成，请重试恢复');
    } finally {
      _active = false;
    }
  }

  static String _randomIdentity() {
    final random = Random.secure();
    return List.generate(
      16,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
  }

  Future<T> _withMaintenance<T>(
    Future<T> Function(BackupRestoreMaintenanceLease lease) operation,
  ) async {
    final external = _maintenanceLease;
    if (external != null) {
      await _database.requireBackupRestoreMaintenance(external);
      return operation(external);
    }
    var lease = _ownedMaintenance;
    if (lease != null) {
      final state = await _database.getBackupRestoreMaintenance();
      if (state.activeLease != lease) {
        _ownedMaintenance = null;
        lease = null;
      }
    }
    if (lease == null) {
      // Retain the attempt before the first await. Both the acquire response
      // and its confirmation read can fail after the durable write succeeds.
      final nonce = _acquisitionNonce ??= _randomIdentity();
      try {
        lease = await _database.acquireBackupRestoreMaintenance(
          bootId: _processBootId,
          connectionId: _connectionId,
          nonce: nonce,
        );
      } catch (_) {
        // Acquisition can commit before its response is lost. Inspect the
        // exact attempt rather than creating or stealing another capability.
        final active =
            (await _database.getBackupRestoreMaintenance()).activeLease;
        if (active == null ||
            active.bootId != _processBootId ||
            active.connectionId != _connectionId ||
            active.nonce != nonce) {
          _acquisitionNonce = null;
          rethrow;
        }
        lease = active;
      }
      _ownedMaintenance = lease;
      _acquisitionNonce = null;
    }
    try {
      return await operation(lease);
    } finally {
      await _releaseOwnedMaintenance();
    }
  }

  Future<void> _releaseOwnedMaintenance() async {
    final lease = _ownedMaintenance;
    if (lease == null) return;
    try {
      await _database.releaseBackupRestoreMaintenance(lease);
      _ownedMaintenance = null;
    } catch (_) {
      // A lost release response is confirmed by the durable state. Retain
      // our capability on uncertainty so this service can retry cleanup;
      // never release a newer owner's lease or clear a pending journal.
      final state = await _database.getBackupRestoreMaintenance();
      if (state.activeLease == lease) rethrow;
      _ownedMaintenance = null;
    }
  }

  void _beginOperation() {
    if (_active) {
      throw const BackupRestoreException('正在恢复备份，请稍候');
    }
    _active = true;
  }

  Future<BackupRestoreReceipt> _resumeJournal(
    AppPreferencesRestoreAccess access,
    String digest,
    BackupRestoreMaintenanceLease lease,
  ) async {
    final pending = await _database.getPendingBackupRestore();
    if (pending == null || pending.receipt.archiveDigest != digest) {
      // Another instance may already have confirmed the same operation. A
      // completed receipt is sufficient; never overwrite its newer settings.
      final receipt = await _database.getBackupRestoreReceipt(digest);
      if (receipt != null && !receipt.preferencesPending) return receipt;
      throw const BackupRestoreException('恢复状态无法确认，请重新启动应用后重试');
    }
    return _applyJournal(access, pending, lease);
  }

  Future<BackupRestoreReceipt> _applyJournal(
    AppPreferencesRestoreAccess access,
    BackupRestoreJournal journal,
    BackupRestoreMaintenanceLease lease,
  ) async {
    final target = BackupArchiveCodec.decodePreferences(
      journal.preferencesPayload,
    );
    try {
      return await _database.completeBackupRestore(
        journal.receipt.archiveDigest,
        maintenanceLease: lease,
        // Hold the database write transaction while confirming the target.
        // Another connection cannot revoke this lease or begin a newer
        // preference recovery while the accepted writes are still in flight.
        applyPreferences: () => access.apply(target),
      );
    } catch (_) {
      final receipt = await _database.getBackupRestoreReceipt(
        journal.receipt.archiveDigest,
      );
      if (receipt != null && !receipt.preferencesPending) return receipt;
      throw const BackupRestoreException('恢复设置已保存，完成状态仍待确认，请重试恢复');
    }
  }

  static AppPreferencesSnapshot _targetPreferences(
    BackupArchive archive,
    AppPreferencesSnapshot destination,
    Map<String, RestoredTrackReference> references,
  ) {
    String remap(String id) => references[id]!.mappedId;

    final offsets = <String, int>{
      ...destination.lyricOffsetsMs,
      for (final entry in archive.preferences.lyricOffsetsMs.entries)
        remap(entry.key): entry.value,
    };
    if (offsets.length > 2000) {
      throw const BackupRestoreException('合并后的歌词偏移超过 2000 条，请先清理后重试');
    }
    final original = archive.preferences.playbackSession;
    final session = original?.remapIdentities({
      for (final id in original.queueIds) id: remap(id),
    });
    final incoming = archive.preferences;
    return AppPreferencesSnapshot(
      themeMode: incoming.themeMode,
      volume: incoming.volume,
      muted: incoming.muted,
      playbackMode: incoming.playbackMode,
      playbackRate: incoming.playbackRate,
      equalizer: incoming.equalizer,
      replayGain: incoming.replayGain,
      crossfade: incoming.crossfade,
      lyricOffsetsMs: offsets,
      playbackSession: session,
    );
  }

  static Map<String, RestoredTrackReference> _archiveReferences(
    BackupArchive archive,
  ) {
    final references = {...archive.database.trackReferences};
    for (final record in archive.database.tracks) {
      final origin = backupTrackOrigin(archive.sourceLibraryId, record.track);
      final reference = RestoredTrackReference(
        libraryId: origin.libraryId,
        trackId: origin.trackId,
        knownOrigin: origin,
      );
      final previous = references[record.track.id];
      references[record.track.id] = previous == null
          ? reference
          : previous.mergedWith(reference);
    }
    final session = archive.preferences.playbackSession;
    for (final id in <String>{
      ...archive.preferences.lyricOffsetsMs.keys,
      ...?session?.queueIds,
      ...?session?.nextUpIds,
      ...?session?.shuffle?.historyIds,
      ...?session?.shuffle?.remainingIds,
    }) {
      references.putIfAbsent(
        id,
        () => RestoredTrackReference(
          libraryId: archive.sourceLibraryId,
          trackId: id,
        ),
      );
    }
    return Map.unmodifiable(references);
  }
}
