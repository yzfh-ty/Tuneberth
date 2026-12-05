import 'package:crypto/crypto.dart';

import '../../features/playback/domain/playback_session_snapshot.dart';
import '../storage/app_preferences.dart';
import '../storage/app_preferences_snapshot.dart';
import '../storage/music_database.dart';
import '../storage/music_database_restore.dart';
import 'backup_archive.dart';
import 'backup_restore_identity.dart';

export '../storage/music_database_restore.dart'
    show BackupRestoreException, BackupRestoreReceipt;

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
    required this.alreadyApplied,
  });

  final Object _owner;
  final BackupArchive _archive;
  final String _destinationPreferences;
  final String _targetPreferences;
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
}

/// Coordinates a durable SQLite merge with deterministic preference recovery.
///
/// Callers must first drain the player's session/history/settings writers and
/// keep controllers unavailable until this operation or recovery completes.
/// SQLite additionally fences other connections while preferences are pending.
/// A platform write failure leaves the stored target intact; startup recovery
/// applies that target before exposing ordinary app controllers.
final class BackupRestoreService {
  BackupRestoreService({required this._database, required this._preferences});

  final MusicDatabase _database;
  final AppPreferences _preferences;
  final Object _identity = Object();
  static const _codec = BackupArchiveCodec();
  bool _active = false;

  /// Strictly validates and freezes the complete archive without writing.
  /// The same settings queue slot covers the destination database snapshot.
  Future<BackupRestorePreview> preview(BackupArchive archive) async {
    final bytes = _codec.encode(archive);
    final frozen = _codec.decode(bytes);
    final digest = sha256.convert(bytes).toString();
    try {
      return await _preferences.withExportSnapshot((destination) async {
        final database = await _database.getBackupSnapshot();
        final receipt = await _database.getBackupRestoreReceipt(digest);
        // A completed import is a no-op even if the user subsequently changed
        // settings. A pending import must retain its already committed target.
        final String target;
        if (receipt == null) {
          target = BackupArchiveCodec.encodePreferences(
            _targetPreferences(frozen, destination),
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
      return await _preferences.withRestoreAccess((access) async {
        final previous = await _database.getBackupRestoreReceipt(
          preview.archiveDigest,
        );
        if (previous != null) {
          if (!previous.preferencesPending) return previous;
          return _resumeJournal(access, preview.archiveDigest);
        }
        if (await _database.getPendingBackupRestore() != null) {
          throw const BackupRestoreException('请先完成上次备份恢复，再导入其他备份');
        }
        final current = BackupArchiveCodec.encodePreferences(access.snapshot());
        if (current != preview._destinationPreferences) {
          throw const BackupRestoreException('设置已发生变化，请重新预览备份', stale: true);
        }
        BackupRestoreReceipt receipt;
        try {
          receipt = await _database.commitBackupRestore(
            BackupRestoreDatabaseRequest(
              archiveDigest: preview.archiveDigest,
              sourceLibraryId: preview._archive.sourceLibraryId,
              incoming: preview._archive.database,
              expectedCatalogRevision: preview.expectedCatalogRevision,
              expectedLocalRevision: preview.expectedLocalRevision,
              preferencesPayload: preview._targetPreferences,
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
        return _resumeJournal(access, preview.archiveDigest);
      });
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
      return await _preferences.withRestoreAccess((access) async {
        final pending = await _database.getPendingBackupRestore();
        if (pending == null) return null;
        return _applyJournal(access, pending);
      });
    } on BackupRestoreException {
      rethrow;
    } catch (_) {
      throw const BackupRestoreException('上次备份恢复尚未完成，请重试恢复');
    } finally {
      _active = false;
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
  ) async {
    final pending = await _database.getPendingBackupRestore();
    if (pending == null || pending.receipt.archiveDigest != digest) {
      // Another instance may already have confirmed the same operation. A
      // completed receipt is sufficient; never overwrite its newer settings.
      final receipt = await _database.getBackupRestoreReceipt(digest);
      if (receipt != null && !receipt.preferencesPending) return receipt;
      throw const BackupRestoreException('恢复状态无法确认，请重新启动应用后重试');
    }
    return _applyJournal(access, pending);
  }

  Future<BackupRestoreReceipt> _applyJournal(
    AppPreferencesRestoreAccess access,
    BackupRestoreJournal journal,
  ) async {
    final target = BackupArchiveCodec.decodePreferences(
      journal.preferencesPayload,
    );
    await access.apply(target);
    try {
      return await _database.completeBackupRestore(
        journal.receipt.archiveDigest,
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
  ) {
    final ids = {
      for (final record in archive.database.tracks)
        record.track.id: backupMappedTrackId(
          archive.sourceLibraryId,
          record.track,
        ),
    };
    String remap(String id) =>
        ids[id] ?? backupRestoredTrackId(archive.sourceLibraryId, id);

    final offsets = <String, int>{
      ...destination.lyricOffsetsMs,
      for (final entry in archive.preferences.lyricOffsetsMs.entries)
        remap(entry.key): entry.value,
    };
    if (offsets.length > 2000) {
      throw const BackupRestoreException('合并后的歌词偏移超过 2000 条，请先清理后重试');
    }
    final original = archive.preferences.playbackSession;
    final shuffle = original?.shuffle;
    final session = original == null
        ? null
        : PlaybackSessionSnapshot(
            queueIds: original.queueIds.map(remap).toList(),
            currentIndex: original.currentIndex,
            position: original.position,
            nextUpIds: original.nextUpIds.map(remap).toList(),
            shuffle: shuffle == null
                ? null
                : PlaybackShuffleSnapshot(
                    historyIds: shuffle.historyIds.map(remap).toList(),
                    cursor: shuffle.cursor,
                    remainingIds: shuffle.remainingIds.map(remap).toList(),
                  ),
          );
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
}
