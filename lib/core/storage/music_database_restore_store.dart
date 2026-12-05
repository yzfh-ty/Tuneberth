part of 'music_database.dart';

Future<void> _createBackupRestoreState(DatabaseExecutor db) async {
  await db.execute('''
    CREATE TABLE backup_restore_receipt (
      digest TEXT PRIMARY KEY,
      added_tracks INTEGER NOT NULL,
      added_playlists INTEGER NOT NULL,
      catalog_revision INTEGER NOT NULL,
      preferences_pending INTEGER NOT NULL CHECK(preferences_pending IN (0, 1))
    )
  ''');
  await db.execute('''
    CREATE TABLE backup_restore_pending (
      singleton INTEGER PRIMARY KEY CHECK(singleton = 1),
      digest TEXT NOT NULL UNIQUE REFERENCES backup_restore_receipt(digest),
      preferences_payload TEXT NOT NULL
    )
  ''');
  await db.execute('''
    CREATE TABLE backup_playlist_origin (
      origin_library_id TEXT NOT NULL,
      origin_playlist_id INTEGER NOT NULL,
      playlist_id INTEGER UNIQUE REFERENCES playlist(id) ON DELETE SET NULL,
      PRIMARY KEY(origin_library_id, origin_playlist_id)
    )
  ''');
  await db.execute('''
    CREATE TABLE restored_identity_reservation (
      origin_library_id TEXT NOT NULL,
      origin_track_id TEXT NOT NULL,
      origin_json TEXT NOT NULL,
      PRIMARY KEY(origin_library_id, origin_track_id)
    )
  ''');
  // A partial preference restore is a durable maintenance boundary. It must
  // fence *other engines* too, including Owner catalog/history/source writes.
  // Reads and receipt recovery remain available. The merge installs the
  // journal last, and completion releases it only after preference readback.
  for (final table in const [
    'music_track',
    'favorite',
    'playlist',
    'playlist_item',
    'play_history',
    'local_library_state',
    'local_identity_reservation',
    'restored_identity_reservation',
    'backup_playlist_origin',
  ]) {
    for (final action in const ['INSERT', 'UPDATE', 'DELETE']) {
      await db.execute('''
        CREATE TRIGGER restore_fence_${table}_${action.toLowerCase()}
        BEFORE $action ON $table
        WHEN EXISTS(SELECT 1 FROM backup_restore_pending)
        BEGIN
          SELECT RAISE(ABORT, 'Backup restore requires recovery');
        END
      ''');
    }
  }
}

void _validateTrackOrigins(Iterable<MusicTrack> tracks) {
  for (final track in tracks) {
    final origin = track.restoredFrom;
    if ((track.sourceType == MusicSourceType.unresolved) != (origin != null) ||
        (origin != null &&
            (track.localIdentityPinned ||
                track.id !=
                    backupRestoredTrackId(origin.libraryId, origin.trackId)))) {
      throw const BackupRestoreException('恢复歌曲的来源信息无效');
    }
    origin?.validate();
  }
}

BackupRestoreReceipt _restoreReceipt(Map<String, Object?> row) {
  if (row['digest'] is! String ||
      !RegExp(r'^[0-9a-f]{64}$').hasMatch(row['digest'] as String) ||
      row['added_tracks'] is! int ||
      (row['added_tracks'] as int) < 0 ||
      row['added_playlists'] is! int ||
      (row['added_playlists'] as int) < 0 ||
      row['catalog_revision'] is! int ||
      (row['catalog_revision'] as int) < 0 ||
      (row['preferences_pending'] != 0 && row['preferences_pending'] != 1)) {
    throw const BackupRestoreException('恢复记录无效，请修复数据后重试');
  }
  return BackupRestoreReceipt(
    archiveDigest: row['digest'] as String,
    preferencesPending: row['preferences_pending'] == 1,
    addedTracks: row['added_tracks'] as int,
    addedPlaylists: row['added_playlists'] as int,
    catalogRevision: row['catalog_revision'] as int,
  );
}

extension BackupRestoreDatabaseOperations on MusicDatabase {
  Future<BackupRestoreReceipt?> getBackupRestoreReceipt(String digest) async {
    final rows = await _db.query(
      'backup_restore_receipt',
      where: 'digest = ?',
      whereArgs: [digest],
    );
    return rows.isEmpty ? null : _restoreReceipt(rows.single);
  }

  Future<BackupRestoreJournal?> getPendingBackupRestore() =>
      _transaction((txn) async {
        final rows = await txn.rawQuery('''
      SELECT r.*, p.preferences_payload FROM backup_restore_pending p
      JOIN backup_restore_receipt r ON r.digest = p.digest WHERE p.singleton = 1
    ''');
        if (rows.isEmpty) {
          if ((await txn.query('backup_restore_pending')).isNotEmpty ||
              (await txn.query(
                'backup_restore_receipt',
                where: 'preferences_pending = 1',
              )).isNotEmpty) {
            throw const BackupRestoreException('恢复记录无效，请修复数据后重试');
          }
          return null;
        }
        final receipt = _restoreReceipt(rows.single);
        if (!receipt.preferencesPending ||
            rows.single['preferences_payload'] is! String) {
          throw const BackupRestoreException('恢复记录无效，请修复数据后重试');
        }
        return BackupRestoreJournal(
          receipt: receipt,
          preferencesPayload: rows.single['preferences_payload'] as String,
        );
      }, exclusive: false);

  Future<BackupRestoreReceipt> completeBackupRestore(String digest) =>
      _transaction((txn) async {
        final receipts = await txn.query(
          'backup_restore_receipt',
          where: 'digest = ?',
          whereArgs: [digest],
        );
        if (receipts.isEmpty) throw const BackupRestoreException('恢复记录不存在');
        final receipt = _restoreReceipt(receipts.single);
        if (!receipt.preferencesPending) return receipt;
        final pending = await txn.query('backup_restore_pending');
        if (pending.length != 1 || pending.single['digest'] != digest) {
          throw const BackupRestoreException('恢复记录不一致，请修复数据后重试');
        }
        await txn.delete(
          'backup_restore_pending',
          where: 'digest = ?',
          whereArgs: [digest],
        );
        await txn.update(
          'backup_restore_receipt',
          {'preferences_pending': 0},
          where: 'digest = ?',
          whereArgs: [digest],
        );
        return _restoreReceipt({...receipts.single, 'preferences_pending': 0});
      });

  /// The only new-restore mutation: data, identity maps, receipt, and the exact
  /// desired preference target either all commit or all roll back. No entered
  /// transaction is replayed after an uncertain SQLite COMMIT acknowledgement.
  Future<BackupRestoreReceipt> commitBackupRestore(
    BackupRestoreDatabaseRequest request,
  ) async {
    if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(request.archiveDigest) ||
        !RegExp(r'^[0-9a-f]{32}$').hasMatch(request.sourceLibraryId) ||
        request.expectedCatalogRevision < 0 ||
        request.expectedLocalRevision < 0 ||
        request.preferencesPayload.isEmpty ||
        utf8.encode(request.preferencesPayload).length > 8 * 1024 * 1024) {
      throw const BackupRestoreException('恢复请求无效');
    }
    final incoming = request.incoming;
    final mapped = <String, MusicTrack>{};
    final origins = <String, RestoredTrackOrigin>{};
    final canonicalRecords = <String, BackupTrackRecord>{};
    final uniqueIds = <String>{};
    for (final record in incoming.tracks) {
      if (!uniqueIds.add(record.track.id)) {
        throw const BackupRestoreException('恢复歌曲重复');
      }
      final origin = backupTrackOrigin(request.sourceLibraryId, record.track);
      origin.validate();
      final id = backupMappedTrackId(request.sourceLibraryId, record.track);
      if (origins[id] != null && origins[id]!.sourceType != origin.sourceType) {
        throw const BackupRestoreException('恢复歌曲来源冲突');
      }
      origins[id] = origin;
      final selected = canonicalRecords[id];
      if (selected == null ||
          record.updatedAtMillis > selected.updatedAtMillis) {
        canonicalRecords[id] = record;
      }
      mapped[record.track.id] = record.track.copyWith(
        id: id,
        sourceType: MusicSourceType.unresolved,
        localIdentityPinned: false,
        restoredFrom: origin,
      );
    }
    _validateTrackOrigins(mapped.values);
    final playlistIds = incoming.playlists.map((row) => row.id).toSet();
    if (playlistIds.length != incoming.playlists.length ||
        incoming.favorites.any((row) => !mapped.containsKey(row.trackId)) ||
        incoming.history.any((row) => !mapped.containsKey(row.trackId)) ||
        incoming.playlistItems.any(
          (row) =>
              !mapped.containsKey(row.trackId) ||
              !playlistIds.contains(row.playlistId),
        )) {
      throw const BackupRestoreException('恢复关联记录无效');
    }

    return _transaction((txn) async {
      final oldReceipt = await txn.query(
        'backup_restore_receipt',
        where: 'digest = ?',
        whereArgs: [request.archiveDigest],
      );
      if (oldReceipt.isNotEmpty) return _restoreReceipt(oldReceipt.single);
      if ((await txn.query('backup_restore_pending')).isNotEmpty) {
        throw const BackupRestoreException('请先完成上次未完成的恢复');
      }
      final revision = await MusicDatabase._readCatalogRevision(txn);
      final local = (await txn.query('local_library_state')).single;
      if (revision != request.expectedCatalogRevision ||
          local['revision'] != request.expectedLocalRevision) {
        throw const BackupRestoreException('曲库已发生变化，请重新预览备份后重试', stale: true);
      }
      final existing = {
        for (final row in await txn.query('music_track'))
          row['id'] as String: row,
      };
      var addedTracks = 0;
      for (final record in canonicalRecords.values) {
        final track = mapped[record.track.id]!;
        final previous = existing[track.id];
        if (previous != null) {
          final old = MusicDatabase._backupTrackFromRow(previous);
          if (old.sourceType != MusicSourceType.unresolved ||
              old.restoredFrom?.libraryId != track.restoredFrom!.libraryId ||
              old.restoredFrom?.trackId != track.restoredFrom!.trackId ||
              old.restoredFrom?.sourceType != track.restoredFrom!.sourceType) {
            throw const BackupRestoreException('恢复歌曲身份冲突，请核对曲库后重试');
          }
          // Keep newer metadata or local edits. Importing the same origin
          // again must not roll the destination back to an older snapshot.
          if ((previous['updated_at'] as int) >= record.updatedAtMillis) {
            continue;
          }
        } else {
          addedTracks++;
        }
        await txn.rawInsert(
          MusicDatabase._upsertTrackSql,
          MusicDatabase._trackToArgs(track, record.updatedAtMillis),
        );
      }
      for (final row in incoming.favorites) {
        await txn.rawInsert(
          '''
          INSERT INTO favorite(track_id, created_at) VALUES(?, ?)
          ON CONFLICT(track_id) DO UPDATE SET created_at = MIN(favorite.created_at, excluded.created_at)
        ''',
          [mapped[row.trackId]!.id, row.createdAtMillis],
        );
      }
      var addedPlaylists = 0;
      final playlistMap = <int, int?>{};
      final newPlaylists = <int>{};
      for (final origin in incoming.restoredPlaylistTombstones) {
        if (!RegExp(r'^[0-9a-f]{32}$').hasMatch(origin.libraryId)) {
          throw const BackupRestoreException('歌单来源标记无效');
        }
        if (incoming.playlists.any(
          (row) =>
              (row.originLibraryId ?? request.sourceLibraryId) ==
                  origin.libraryId &&
              (row.originPlaylistId ?? row.id) == origin.playlistId,
        )) {
          continue;
        }
        // Merge keeps existing destination data. A tombstone only reserves
        // an as-yet absent origin; it never deletes an existing playlist.
        await txn.insert('backup_playlist_origin', {
          'origin_library_id': origin.libraryId,
          'origin_playlist_id': origin.playlistId,
          'playlist_id': null,
        }, conflictAlgorithm: ConflictAlgorithm.ignore);
      }
      for (final row in incoming.playlists) {
        final originLibraryId = row.originLibraryId ?? request.sourceLibraryId;
        final originPlaylistId = row.originPlaylistId ?? row.id;
        final previous = await txn.query(
          'backup_playlist_origin',
          where: 'origin_library_id = ? AND origin_playlist_id = ?',
          whereArgs: [originLibraryId, originPlaylistId],
        );
        if (previous.isNotEmpty) {
          // Null is an explicit destination deletion tombstone.
          playlistMap[row.id] = previous.single['playlist_id'] as int?;
          continue;
        }
        final id = await txn.insert('playlist', {
          'name': row.name,
          'created_at': row.createdAtMillis,
          'updated_at': row.updatedAtMillis,
        });
        await txn.insert('backup_playlist_origin', {
          'origin_library_id': originLibraryId,
          'origin_playlist_id': originPlaylistId,
          'playlist_id': id,
        });
        playlistMap[row.id] = id;
        newPlaylists.add(id);
        addedPlaylists++;
      }
      final nextPositions = <int, int>{};
      final existingItems = <int, Set<String>>{};
      for (final row in incoming.playlistItems) {
        final id = playlistMap[row.playlistId];
        if (id == null) continue;
        var position = row.position;
        if (!newPlaylists.contains(id)) {
          if (!nextPositions.containsKey(id)) {
            final result = await txn.rawQuery(
              'SELECT COALESCE(MAX(position), -1) AS p FROM playlist_item WHERE playlist_id = ?',
              [id],
            );
            nextPositions[id] = result.single['p'] as int;
            existingItems[id] = {
              for (final item in await txn.query(
                'playlist_item',
                columns: ['track_id'],
                where: 'playlist_id = ?',
                whereArgs: [id],
              ))
                item['track_id'] as String,
            };
          }
          if (existingItems[id]!.contains(mapped[row.trackId]!.id)) continue;
          if (nextPositions[id] == 0x7fffffffffffffff) {
            throw const BackupRestoreException('歌单排序空间不足，请整理歌单后重试');
          }
          position = nextPositions[id]! + 1;
          nextPositions[id] = position;
          existingItems[id]!.add(mapped[row.trackId]!.id);
        }
        await txn.insert('playlist_item', {
          'playlist_id': id,
          'track_id': mapped[row.trackId]!.id,
          'position': position,
        }, conflictAlgorithm: ConflictAlgorithm.ignore);
      }
      for (final row in incoming.history) {
        await txn.rawInsert(
          '''
          INSERT INTO play_history(track_id, last_position_ms, play_count, last_played_at) VALUES(?, ?, ?, ?)
          ON CONFLICT(track_id) DO UPDATE SET
            last_position_ms = CASE WHEN excluded.last_played_at > play_history.last_played_at
              THEN excluded.last_position_ms ELSE play_history.last_position_ms END,
            play_count = MAX(play_history.play_count, excluded.play_count),
            last_played_at = MAX(play_history.last_played_at, excluded.last_played_at)
        ''',
          [
            mapped[row.trackId]!.id,
            row.lastPositionMs,
            row.playCount,
            row.lastPlayedAtMillis,
          ],
        );
      }
      // Imported reservations cannot claim a raw identity in this device's
      // scanner. Retain the flattened origin, including trackless tombstones.
      final reservations = <RestoredTrackOrigin>{
        ...incoming.restoredIdentityReservations,
      };
      for (final id in incoming.reservedIdentityIds) {
        final track = mapped[id];
        reservations.add(
          track?.restoredFrom ??
              RestoredTrackOrigin(
                libraryId: request.sourceLibraryId,
                trackId: id,
                sourceType: MusicSourceType.local,
                wasLocalIdentityPinned: true,
              ),
        );
      }
      for (final origin in reservations) {
        origin.validate();
        if (origin.sourceType != MusicSourceType.local ||
            !origin.wasLocalIdentityPinned) {
          throw const BackupRestoreException('恢复的本地身份保留记录无效');
        }
        await txn.insert('restored_identity_reservation', {
          'origin_library_id': origin.libraryId,
          'origin_track_id': origin.trackId,
          'origin_json': origin.encode(),
        }, conflictAlgorithm: ConflictAlgorithm.ignore);
      }
      final committedRevision = await MusicDatabase._readCatalogRevision(txn);
      await txn.insert('backup_restore_receipt', {
        'digest': request.archiveDigest,
        'added_tracks': addedTracks,
        'added_playlists': addedPlaylists,
        'catalog_revision': committedRevision,
        'preferences_pending': 1,
      });
      await txn.insert('backup_restore_pending', {
        'singleton': 1,
        'digest': request.archiveDigest,
        'preferences_payload': request.preferencesPayload,
      });
      return BackupRestoreReceipt(
        archiveDigest: request.archiveDigest,
        preferencesPending: true,
        addedTracks: addedTracks,
        addedPlaylists: addedPlaylists,
        catalogRevision: committedRevision,
      );
    });
  }
}
