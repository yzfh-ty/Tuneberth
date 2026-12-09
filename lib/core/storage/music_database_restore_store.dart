part of 'music_database.dart';

const _restoreFencedTables = [
  'music_track',
  'favorite',
  'playlist',
  'playlist_item',
  'play_history',
  'local_library_state',
  'local_identity_reservation',
  'restored_identity_reservation',
  'backup_playlist_origin',
  'restored_track_reference',
];

// Match the archive's maximum logical collection size. References survive
// deletions, so several individually valid imports must not grow it unbounded.
const _maxRestoredTrackReferences = 500000;

Future<void> _createRestoredTrackReferenceState(DatabaseExecutor db) async {
  await db.execute('''
    CREATE TABLE restored_track_reference (
      mapped_id TEXT NOT NULL PRIMARY KEY,
      origin_library_id TEXT NOT NULL,
      origin_track_id TEXT NOT NULL,
      known_origin_json TEXT,
      UNIQUE(origin_library_id, origin_track_id)
    )
  ''');
}

Future<void> _createRestoredTrackReferenceCatalogTriggers(
  DatabaseExecutor db,
) async {
  for (final action in const ['INSERT', 'UPDATE', 'DELETE']) {
    await db.execute('''
      CREATE TRIGGER catalog_restored_track_reference_${action.toLowerCase()}
      AFTER $action ON restored_track_reference
      BEGIN
        UPDATE library_catalog_state SET revision = revision + 1
          WHERE singleton = 1;
      END
    ''');
  }
}

Future<void> _installRestoredTrackReferenceFences(DatabaseExecutor db) async {
  for (final action in const ['INSERT', 'UPDATE', 'DELETE']) {
    final name =
        'restore_fence_restored_track_reference_${action.toLowerCase()}';
    await db.execute('DROP TRIGGER IF EXISTS $name');
    await db.execute('''
      CREATE TRIGGER $name BEFORE $action ON restored_track_reference
      WHEN EXISTS(SELECT 1 FROM backup_restore_pending)
        OR EXISTS(SELECT 1 FROM backup_restore_maintenance)
      BEGIN
        SELECT RAISE(ABORT, 'Backup restore requires recovery');
      END
    ''');
  }
}

RestoredTrackReference _referenceForOrigin(RestoredTrackOrigin origin) =>
    RestoredTrackReference(
      libraryId: origin.libraryId,
      trackId: origin.trackId,
      knownOrigin: origin,
    );

bool _validReferenceKey(String key) =>
    key.isNotEmpty && key.length <= 512 && utf8.decode(utf8.encode(key)) == key;

RestoredTrackReference _referenceMatchingTrack(
  RestoredTrackReference reference,
  MusicTrack track,
) {
  final origin = track.restoredFrom;
  if (track.sourceType != MusicSourceType.unresolved ||
      origin == null ||
      track.localIdentityPinned ||
      track.id != reference.mappedId) {
    throw const FormatException('恢复歌曲引用与歌曲身份冲突');
  }
  return reference.mergedWith(_referenceForOrigin(origin));
}

Future<Map<String, RestoredTrackReference>> _readTrackReferences(
  DatabaseExecutor db, {
  required Iterable<MusicTrack> tracks,
  List<Map<String, Object?>>? rows,
}) async {
  final byId = {for (final track in tracks) track.id: track};
  final references = <String, RestoredTrackReference>{};
  try {
    final storedRows =
        rows ??
        await db.query(
          'restored_track_reference',
          orderBy: 'mapped_id ASC',
          limit: _maxRestoredTrackReferences + 1,
        );
    if (storedRows.length > _maxRestoredTrackReferences) {
      throw const FormatException();
    }
    for (final row in storedRows) {
      final known = row['known_origin_json'];
      if (known != null && known is! String) {
        throw const FormatException();
      }
      final reference = RestoredTrackReference(
        libraryId: MusicDatabase._backupText(row, 'origin_library_id'),
        trackId: MusicDatabase._backupText(row, 'origin_track_id'),
        knownOrigin: known == null
            ? null
            : RestoredTrackOrigin.decode(known as String),
      );
      reference.validate();
      final id = MusicDatabase._backupText(row, 'mapped_id');
      if (id != reference.mappedId || references.containsKey(id)) {
        throw const FormatException();
      }
      final track = byId[id];
      references[id] = track == null
          ? reference
          : _referenceMatchingTrack(reference, track);
    }
    return references;
  } on FormatException {
    throw MusicDatabase._invalidBackupData();
  }
}

/// Persists only logical provenance. No path, account or grant is inferred.
/// The caller owns the same transaction as any accompanying music-row writes.
Future<void> _mergeStoredTrackReferences(
  DatabaseExecutor db,
  Iterable<RestoredTrackReference> incoming,
) async {
  final accepted = <String, RestoredTrackReference>{};
  for (final candidate in incoming) {
    candidate.validate();
    final id = candidate.mappedId;
    accepted[id] = accepted[id]?.mergedWith(candidate) ?? candidate;
    if (accepted.length > _maxRestoredTrackReferences) {
      throw const BackupRestoreException('恢复歌曲引用超过上限，未更改曲库');
    }
  }
  final storedRows = await db.query(
    'restored_track_reference',
    limit: _maxRestoredTrackReferences + 1,
  );
  if (accepted.isEmpty && storedRows.isEmpty) return;
  final tracks = (await db.query('music_track'))
      .map(MusicDatabase._backupTrackFromRow)
      .toList(growable: false);
  final byId = {for (final track in tracks) track.id: track};
  final stored = await _readTrackReferences(
    db,
    tracks: tracks,
    rows: storedRows,
  );
  if ({...stored.keys, ...accepted.keys}.length > _maxRestoredTrackReferences) {
    throw const BackupRestoreException('合并后的恢复歌曲引用超过上限，未更改曲库');
  }
  final previousRows = {
    for (final row in storedRows) row['mapped_id'] as String: row,
  };
  for (final candidate in accepted.values) {
    final id = candidate.mappedId;
    var reference = stored[id]?.mergedWith(candidate) ?? candidate;
    final track = byId[id];
    if (track != null) reference = _referenceMatchingTrack(reference, track);
    // Skip equal writes: a no-op retry must not invalidate another preview.
    final previous = previousRows[id];
    if (previous != null &&
        previous['origin_library_id'] == reference.libraryId &&
        previous['origin_track_id'] == reference.trackId &&
        previous['known_origin_json'] == reference.knownOrigin?.encode()) {
      stored[id] = reference;
      continue;
    }
    await db.rawInsert(
      '''
      INSERT INTO restored_track_reference(
        mapped_id, origin_library_id, origin_track_id, known_origin_json
      ) VALUES(?, ?, ?, ?)
      ON CONFLICT(mapped_id) DO UPDATE SET known_origin_json = excluded.known_origin_json
    ''',
      [
        id,
        reference.libraryId,
        reference.trackId,
        reference.knownOrigin?.encode(),
      ],
    );
    previousRows[id] = {
      'mapped_id': id,
      'origin_library_id': reference.libraryId,
      'origin_track_id': reference.trackId,
      'known_origin_json': reference.knownOrigin?.encode(),
    };
    stored[id] = reference;
  }
}

Future<void> _backfillRestoredTrackReferences(DatabaseExecutor db) async {
  final tracks = (await db.query(
    'music_track',
    where: 'source_type = ?',
    whereArgs: [MusicSourceType.unresolved.name],
  )).map(MusicDatabase._backupTrackFromRow).toList(growable: false);
  _validateTrackOrigins(tracks);
  await _mergeStoredTrackReferences(db, [
    for (final track in tracks) _referenceForOrigin(track.restoredFrom!),
  ]);
}

Future<void> _createBackupRestoreMaintenanceState(DatabaseExecutor db) async {
  await db.execute('''
    CREATE TABLE backup_restore_maintenance_state (
      singleton INTEGER PRIMARY KEY CHECK(singleton = 1),
      generation INTEGER NOT NULL CHECK(typeof(generation) = 'integer' AND generation >= 0)
    )
  ''');
  await db.insert('backup_restore_maintenance_state', {
    'singleton': 1,
    'generation': 0,
  });
  await db.execute('''
    CREATE TABLE backup_restore_maintenance (
      singleton INTEGER PRIMARY KEY CHECK(singleton = 1),
      boot_id TEXT NOT NULL,
      connection_id TEXT NOT NULL,
      generation INTEGER NOT NULL UNIQUE,
      token TEXT NOT NULL UNIQUE,
      nonce TEXT NOT NULL
    )
  ''');
  await db.execute('''
    CREATE TABLE backup_restore_maintenance_nonce (
      boot_id TEXT NOT NULL,
      connection_id TEXT NOT NULL,
      nonce TEXT NOT NULL,
      generation INTEGER NOT NULL UNIQUE,
      PRIMARY KEY(boot_id, connection_id, nonce)
    )
  ''');
  // Upgrade the v6 journal-only fence. A reservation is retained until the
  // runtime graph is rebuilt, including after the pending journal is cleared.
  for (final table in _restoreFencedTables) {
    for (final action in const ['INSERT', 'UPDATE', 'DELETE']) {
      final name = 'restore_fence_${table}_${action.toLowerCase()}';
      await db.execute('DROP TRIGGER IF EXISTS $name');
      await db.execute('''
        CREATE TRIGGER $name BEFORE $action ON $table
        WHEN EXISTS(SELECT 1 FROM backup_restore_pending)
          OR EXISTS(SELECT 1 FROM backup_restore_maintenance)
        BEGIN
          SELECT RAISE(ABORT, 'Backup restore requires recovery');
        END
      ''');
    }
  }
}

Map<String, Object?> _maintenanceRow(BackupRestoreMaintenanceLease lease) => {
  'singleton': 1,
  'boot_id': lease.bootId,
  'connection_id': lease.connectionId,
  'generation': lease.generation,
  'token': lease.token,
  'nonce': lease.nonce,
};

Future<BackupRestoreMaintenanceState> _readRestoreMaintenance(
  DatabaseExecutor db,
) async {
  final states = await db.query('backup_restore_maintenance_state');
  if (states.length != 1 ||
      states.single['singleton'] != 1 ||
      states.single['generation'] is! int ||
      (states.single['generation'] as int) < 0) {
    throw const BackupRestoreException('恢复维护状态无效，请修复数据后重试');
  }
  final active = await db.query('backup_restore_maintenance');
  final ledgerSummary = (await db.rawQuery('''
    SELECT COUNT(*) AS count, COALESCE(MAX(generation), 0) AS maximum,
      COALESCE(MIN(generation), 0) AS minimum
    FROM backup_restore_maintenance_nonce
  ''')).single;
  final generation = states.single['generation'] as int;
  if (ledgerSummary['count'] != generation ||
      ledgerSummary['maximum'] != generation ||
      ledgerSummary['minimum'] != (generation == 0 ? 0 : 1) ||
      generation > backupRestoreMaintenanceNonceLimit) {
    throw const BackupRestoreException('恢复维护状态无效，请修复数据后重试');
  }
  BackupRestoreMaintenanceLease? lease;
  if (active.isNotEmpty) {
    if (active.length != 1 || active.single['singleton'] != 1) {
      throw const BackupRestoreException('恢复维护状态无效，请修复数据后重试');
    }
    final row = active.single;
    lease = BackupRestoreMaintenanceLease.fromJson({
      'bootId': row['boot_id'],
      'connectionId': row['connection_id'],
      'generation': row['generation'],
      'token': row['token'],
      'nonce': row['nonce'],
    });
    final ledger = await db.query(
      'backup_restore_maintenance_nonce',
      where: 'boot_id = ? AND connection_id = ? AND nonce = ?',
      whereArgs: [lease.bootId, lease.connectionId, lease.nonce],
    );
    if (states.single['generation'] != lease.generation ||
        ledger.length != 1 ||
        ledger.single['generation'] != lease.generation) {
      throw const BackupRestoreException('恢复维护状态无效，请修复数据后重试');
    }
  }
  final pending = await db.query('backup_restore_pending');
  final pendingReceipts = await db.query(
    'backup_restore_receipt',
    where: 'preferences_pending = 1',
  );
  String? digest;
  if (pending.isNotEmpty || pendingReceipts.isNotEmpty) {
    if (pending.length != 1 ||
        pending.single['singleton'] != 1 ||
        pendingReceipts.length != 1 ||
        pending.single['digest'] != pendingReceipts.single['digest']) {
      throw const BackupRestoreException('恢复记录无效，请修复数据后重试');
    }
    digest = _restoreReceipt(pendingReceipts.single).archiveDigest;
  }
  return BackupRestoreMaintenanceState(
    activeLease: lease,
    pendingDigest: digest,
  );
}

Future<void> _requireRestoreMaintenance(
  DatabaseExecutor db,
  BackupRestoreMaintenanceLease lease,
) async {
  lease.validate();
  if ((await _readRestoreMaintenance(db)).activeLease != lease) {
    throw const BackupRestoreException('恢复维护凭据已失效，请重新进入恢复流程', stale: true);
  }
}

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
  for (final table in _restoreFencedTables) {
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
  /// Relocates verified offline bodies without changing their logical identity
  /// or source metadata. A warm graph transition must supply its exact lease;
  /// cold recovery may run only while no restore maintenance/journal exists.
  Future<int> relocateOfflineMedia({
    required List<MusicTrack> before,
    required List<MusicTrack> after,
    BackupRestoreMaintenanceLease? maintenanceLease,
  }) async {
    final oldById = {for (final track in before) track.id: track};
    final newById = {for (final track in after) track.id: track};
    if (oldById.length != before.length ||
        newById.length != after.length ||
        oldById.length != newById.length ||
        !oldById.keys.toSet().containsAll(newById.keys)) {
      throw const BackupRestoreException('离线目录迁移的歌曲身份不一致');
    }
    bool validLocation(String location) {
      if (location.isEmpty ||
          location.length > 32768 ||
          location.contains('\u0000')) {
        return false;
      }
      final uri = Uri.tryParse(location);
      return location.startsWith('content://')
          ? uri != null &&
                uri.host.isNotEmpty &&
                uri.path.isNotEmpty &&
                !uri.hasQuery &&
                !uri.hasFragment &&
                uri.userInfo.isEmpty
          : p.isAbsolute(location);
    }

    for (final entry in newById.entries) {
      final previous = oldById[entry.key]!;
      final next = entry.value;
      if (!previous.isOffline ||
          !next.isOffline ||
          previous.sourceId != next.sourceId ||
          previous.sha1.toLowerCase() != next.sha1.toLowerCase() ||
          previous.fileSize != next.fileSize ||
          !validLocation(previous.filePath) ||
          !validLocation(next.filePath)) {
        throw const BackupRestoreException('离线目录迁移的内容身份无效');
      }
      if (previous.filePath != next.filePath &&
          (next.fileSize <= 0 ||
              !RegExp(r'^[a-fA-F0-9]{40}$').hasMatch(next.sha1))) {
        throw const BackupRestoreException('离线目录迁移需要完整内容核验');
      }
    }
    return _transaction((txn) async {
      final maintenance = await _readRestoreMaintenance(txn);
      if (maintenanceLease == null) {
        if (maintenance.blocked) throw const BackupRestoreException('请先完成曲库维护');
      } else {
        await _requireRestoreMaintenance(txn, maintenanceLease);
        if (maintenance.pendingDigest != null) {
          throw const BackupRestoreException('请先完成备份恢复');
        }
      }
      final rows = await txn.query(
        'music_track',
        where: 'source_type = ?',
        whereArgs: [MusicSourceType.offline.name],
      );
      final actual = {for (final row in rows) row['id'] as String: row};
      for (final entry in newById.entries) {
        final row = actual[entry.key];
        if (row == null) {
          throw const BackupRestoreException('离线歌曲已发生变化', stale: true);
        }
        final current = MusicDatabase._backupTrackFromRow(row);
        final previous = oldById[entry.key]!;
        if (current.sourceId != previous.sourceId ||
            current.sha1.toLowerCase() != previous.sha1.toLowerCase() ||
            current.fileSize != previous.fileSize ||
            (current.filePath != previous.filePath &&
                current.filePath != entry.value.filePath)) {
          throw const BackupRestoreException('离线歌曲已发生变化', stale: true);
        }
      }
      if (maintenanceLease != null) {
        await txn.delete('backup_restore_maintenance');
      }
      for (final entry in newById.entries) {
        if (actual[entry.key]!['file_path'] == entry.value.filePath) continue;
        await txn.update(
          'music_track',
          {'file_path': entry.value.filePath},
          where: 'id = ?',
          whereArgs: [entry.key],
        );
      }
      if (maintenanceLease != null) {
        await txn.insert(
          'backup_restore_maintenance',
          _maintenanceRow(maintenanceLease),
        );
      }
      return MusicDatabase._readCatalogRevision(txn);
    });
  }

  /// Does not repair roots, register cloud identities or advance revisions.
  /// Lease validation, journal state and all rows share one SQLite snapshot.
  Future<MusicDatabasePreparationSnapshot> captureGraphPreparation(
    BackupRestoreMaintenanceLease lease,
  ) => _transaction((txn) async {
    await _requireRestoreMaintenance(txn, lease);
    final maintenance = await _readRestoreMaintenance(txn);
    if (maintenance.pendingDigest != null) {
      throw const BackupRestoreException('请先完成恢复设置，再准备播放器');
    }
    final revision = await MusicDatabase._readCatalogRevision(txn);
    final rows = await txn.query('music_track');
    final favorites = await txn.query('favorite', columns: ['track_id']);
    final playlists = await MusicDatabase._readPlaylistRows(txn);
    final local = (await txn.query('local_library_state')).single;
    final reservations = await txn.query('local_identity_reservation');
    final tracks = rows
        .map(MusicDatabase._backupTrackFromRow)
        .toList(growable: false);
    final references = await _readTrackReferences(txn, tracks: tracks);
    return MusicDatabasePreparationSnapshot(
      catalog: LibraryCatalogSnapshot(
        revision: revision,
        tracks: tracks,
        favoriteIds: favorites.map((row) => row['track_id'] as String),
        playlists: MusicDatabase._decodePlaylists(
          playlists.rows,
          playlists.items,
        ),
      ),
      local: LocalLibrarySnapshot(
        revision: local['revision'] as int,
        roots: MusicDatabase._decodeLocalRoots(local['roots_json']),
        tracks: tracks.where(
          (track) => track.sourceType == MusicSourceType.local,
        ),
        reservedIdentityIds: reservations.map(
          (row) => row['track_id'] as String,
        ),
      ),
      trackReferences: references,
    );
  }, exclusive: false);

  /// Ordinary session hydration must not observe a partially restored library
  /// with an earlier preference target. The gate and rows share one snapshot.
  Future<MusicDatabaseSessionSnapshot> captureSessionRestoration() =>
      _transaction((txn) async {
        if ((await _readRestoreMaintenance(txn)).blocked) {
          throw const BackupRestoreException('恢复维护尚未完成，暂时无法恢复播放会话');
        }
        final tracks = (await txn.query('music_track'))
            .map(MusicDatabase._backupTrackFromRow)
            .toList(growable: false);
        return MusicDatabaseSessionSnapshot(
          tracks: tracks,
          trackReferences: await _readTrackReferences(txn, tracks: tracks),
        );
      }, exclusive: false);

  /// One SQLite snapshot of the persistent gate, including a journal left by a
  /// prior connection. Different boot IDs do not authorize takeover.
  Future<BackupRestoreMaintenanceState> getBackupRestoreMaintenance() =>
      _transaction(_readRestoreMaintenance, exclusive: false);

  /// A prepared graph may only become live after its own maintenance interval
  /// ended. An empty gate after a different interval is not that confirmation.
  /// The candidate already proved possession of this capability at preparation;
  /// this read does not release a lease or infer native Owner acknowledgement.
  Future<void> confirmPreparedGraphMaintenanceReleased(
    BackupRestoreMaintenanceLease lease,
  ) => _transaction((txn) async {
    lease.validate();
    final state = await _readRestoreMaintenance(txn);
    final generation = (await txn.query('backup_restore_maintenance_state'))
        .single['generation'];
    final ledger = await txn.query(
      'backup_restore_maintenance_nonce',
      where: 'boot_id = ? AND connection_id = ? AND nonce = ?',
      whereArgs: [lease.bootId, lease.connectionId, lease.nonce],
    );
    if (state.blocked ||
        generation != lease.generation ||
        ledger.length != 1 ||
        ledger.single['generation'] != lease.generation) {
      throw const BackupRestoreException('候选播放器的维护释放尚未确认', stale: true);
    }
  }, exclusive: false);

  Future<void> requireBackupRestoreMaintenance(
    BackupRestoreMaintenanceLease lease,
  ) => _transaction(
    (txn) => _requireRestoreMaintenance(txn, lease),
    exclusive: false,
  );

  Future<BackupRestoreMaintenanceLease> acquireBackupRestoreMaintenance({
    required String bootId,
    required String connectionId,
    required String nonce,
  }) async {
    final identifier = RegExp(r'^[A-Za-z0-9_.:-]{1,128}$');
    if (!identifier.hasMatch(bootId) ||
        !identifier.hasMatch(connectionId) ||
        !identifier.hasMatch(nonce)) {
      throw const BackupRestoreException('恢复维护请求无效');
    }
    return _transaction((txn) async {
      final state = await _readRestoreMaintenance(txn);
      final active = state.activeLease;
      if (active != null) {
        if (active.bootId == bootId &&
            active.connectionId == connectionId &&
            active.nonce == nonce) {
          return active;
        }
        throw const BackupRestoreException('其他恢复维护仍在进行，请稍后重试');
      }
      if ((await txn.query(
        'backup_restore_maintenance_nonce',
        where: 'boot_id = ? AND connection_id = ? AND nonce = ?',
        whereArgs: [bootId, connectionId, nonce],
      )).isNotEmpty) {
        throw const BackupRestoreException('恢复维护请求已失效，请重新进入恢复流程', stale: true);
      }
      final count =
          (await txn.rawQuery(
                'SELECT COUNT(*) FROM backup_restore_maintenance_nonce',
              )).single.values.single!
              as int;
      if (count >= backupRestoreMaintenanceNonceLimit) {
        throw const BackupRestoreException('恢复维护记录已达上限，请修复数据后重试');
      }
      final generation =
          (await txn.query('backup_restore_maintenance_state'))
                  .single['generation']
              as int;
      if (generation == 0x7fffffffffffffff) {
        throw const BackupRestoreException('恢复维护代次已达上限，请修复数据后重试');
      }
      final random = Random.secure();
      final lease = BackupRestoreMaintenanceLease(
        bootId: bootId,
        connectionId: connectionId,
        generation: generation + 1,
        token: List.generate(
          32,
          (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
        ).join(),
        nonce: nonce,
      );
      await txn.update('backup_restore_maintenance_state', {
        'generation': lease.generation,
      });
      await txn.insert('backup_restore_maintenance_nonce', {
        'boot_id': bootId,
        'connection_id': connectionId,
        'nonce': nonce,
        'generation': lease.generation,
      });
      await txn.insert('backup_restore_maintenance', _maintenanceRow(lease));
      return lease;
    });
  }

  Future<BackupRestoreMaintenanceState> releaseBackupRestoreMaintenance(
    BackupRestoreMaintenanceLease lease,
  ) async {
    lease.validate();
    return _transaction((txn) async {
      final state = await _readRestoreMaintenance(txn);
      if (state.activeLease != lease) return state;
      await txn.delete('backup_restore_maintenance');
      return _readRestoreMaintenance(txn);
    });
  }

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

  /// Confirms preferences while holding the same write transaction that
  /// validates the capability and completes its journal. [applyPreferences]
  /// must only write the deterministic preference target; it must not access
  /// this or another SQLite connection, or wait for a maintenance release.
  /// Its failure leaves the journal intact and is never replayed internally.
  Future<BackupRestoreReceipt> completeBackupRestore(
    String digest, {
    required BackupRestoreMaintenanceLease maintenanceLease,
    Future<void> Function()? applyPreferences,
  }) => _transaction((txn) async {
    await _requireRestoreMaintenance(txn, maintenanceLease);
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
    // Keep the SQLite write reservation across the confirmed preference
    // target. Revocation cannot race a delayed preference write from an
    // old engine. A failure rolls back this journal completion and leaves
    // its deterministic target available for recovery, never replayed here.
    await applyPreferences?.call();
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
    // Request maps may be caller-owned. Freeze before the first asynchronous
    // database operation, just as the incoming snapshot freezes its own map.
    final requestedReferences = Map<String, RestoredTrackReference>.of(
      request.trackReferences,
    );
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
    final sourceReferences = <String, RestoredTrackReference>{};
    final canonicalReferences = <String, RestoredTrackReference>{};
    void acceptReference(String key, RestoredTrackReference candidate) {
      if (!_validReferenceKey(key)) {
        throw const BackupRestoreException('恢复歌曲引用身份无效');
      }
      candidate.validate();
      final reference =
          sourceReferences[key]?.mergedWith(candidate) ?? candidate;
      sourceReferences[key] = reference;
      final id = reference.mappedId;
      canonicalReferences[id] =
          canonicalReferences[id]?.mergedWith(reference) ?? reference;
      if (sourceReferences.length > _maxRestoredTrackReferences ||
          canonicalReferences.length > _maxRestoredTrackReferences) {
        throw const BackupRestoreException('恢复歌曲引用超过上限，未更改曲库');
      }
    }

    for (final entry in incoming.trackReferences.entries) {
      acceptReference(entry.key, entry.value);
    }
    for (final entry in requestedReferences.entries) {
      acceptReference(entry.key, entry.value);
    }
    final uniqueIds = <String>{};
    for (final record in incoming.tracks) {
      if (!uniqueIds.add(record.track.id)) {
        throw const BackupRestoreException('恢复歌曲重复');
      }
      final origin = backupTrackOrigin(request.sourceLibraryId, record.track);
      origin.validate();
      acceptReference(record.track.id, _referenceForOrigin(origin));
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
    // Several archive IDs may identify one original song. Their pin flag is
    // conservative source knowledge, not a right to pin a destination file.
    for (final entry in mapped.entries.toList(growable: false)) {
      mapped[entry.key] = entry.value.copyWith(
        restoredFrom: canonicalReferences[entry.value.id]!.knownOrigin!,
      );
    }
    _validateTrackOrigins(mapped.values);
    final metadataByTarget = <String, BackupMetadataOverrideRecord>{};
    final metadataIds = <String>{};
    final incomingSources = {
      for (final record in incoming.tracks) record.track.id: record.track,
    };
    for (final record in incoming.metadataOverrides) {
      record.value.validate();
      final source = incomingSources[record.trackId];
      if (!metadataIds.add(record.trackId) ||
          source == null ||
          !record.value.matches(source) ||
          record.updatedAtMillis < 0) {
        throw const BackupRestoreException('恢复歌曲信息覆盖无效');
      }
      final id = mapped[record.trackId]!.id;
      final old = metadataByTarget[id];
      if (old == null ||
          record.updatedAtMillis > old.updatedAtMillis ||
          (record.updatedAtMillis == old.updatedAtMillis &&
              record.trackId.compareTo(old.trackId) < 0)) {
        metadataByTarget[id] = record;
      }
    }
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
      await _requireRestoreMaintenance(txn, request.maintenanceLease);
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
      // SQLite's write transaction excludes competing writers while the
      // capability is temporarily removed. Any failure rolls this deletion
      // back; success reinstalls the reservation before installing the journal.
      await txn.delete('backup_restore_maintenance');
      final existing = {
        for (final row in await txn.query('music_track'))
          row['id'] as String: row,
      };
      await _mergeStoredTrackReferences(txn, canonicalReferences.values);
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
      // User labels only follow identical content. Destination choices,
      // including explicit resets, win over incoming archived labels.
      for (final entry in metadataByTarget.entries) {
        final targets = await txn.query(
          'music_track',
          where: 'id = ?',
          whereArgs: [entry.key],
          limit: 1,
        );
        if (targets.isEmpty) throw const BackupRestoreException('恢复歌曲信息覆盖无效');
        final target = MusicDatabase._backupTrackFromRow(targets.single);
        final rows = await txn.query(
          'track_metadata_override',
          where: 'track_id = ?',
          whereArgs: [entry.key],
          limit: 1,
        );
        if (rows.isNotEmpty &&
            _metadataOverrideFromRow(rows.single).matches(target)) {
          continue;
        }
        final record = entry.value;
        if (!record.value.matches(target)) continue;
        await txn.insert('track_metadata_override', {
          'track_id': entry.key,
          'value_json': record.value.encode(),
          'updated_at': record.updatedAtMillis,
        }, conflictAlgorithm: ConflictAlgorithm.replace);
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
      await txn.insert(
        'backup_restore_maintenance',
        _maintenanceRow(request.maintenanceLease),
      );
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

extension RestoredMediaRelinkDatabaseOperations on MusicDatabase {
  /// Attaches a freshly verified current source to the stable restored
  /// identity. Collection/history rows and the durable queue ID stay intact.
  /// The catalog revision is a compare-and-swap boundary for the user preview.
  Future<void> commitRestoredMediaRelink({
    required int expectedCatalogRevision,
    required MusicTrack missingTrack,
    required MusicTrack selectedTarget,
  }) => _transaction((txn) async {
    if (expectedCatalogRevision < 0 ||
        missingTrack.id.isEmpty ||
        selectedTarget.id.isEmpty ||
        missingTrack.id == selectedTarget.id ||
        !missingTrack.needsRelink ||
        missingTrack.restoredFrom == null ||
        missingTrack.isTemporary ||
        selectedTarget.needsRelink ||
        selectedTarget.isTemporary ||
        (selectedTarget.sourceType != MusicSourceType.local &&
            selectedTarget.sourceType != MusicSourceType.cloud115 &&
            !(selectedTarget.sourceType == MusicSourceType.offline &&
                selectedTarget.id.startsWith('offline:'))) ||
        missingTrack.fileSize <= 0 ||
        selectedTarget.fileSize != missingTrack.fileSize ||
        !RegExp(r'^[0-9a-fA-F]{40}$').hasMatch(missingTrack.sha1) ||
        selectedTarget.sha1.toLowerCase() != missingTrack.sha1.toLowerCase()) {
      throw const BackupRestoreException('重新关联信息无效，请重新选择曲目');
    }

    if (await MusicDatabase._readCatalogRevision(txn) !=
        expectedCatalogRevision) {
      throw const BackupRestoreException('曲库已发生变化，请重新选择并核对曲目', stale: true);
    }
    final missingRows = await txn.query(
      'music_track',
      where: 'id = ?',
      whereArgs: [missingTrack.id],
      limit: 1,
    );
    final targetRows = await txn.query(
      'music_track',
      where: 'id = ?',
      whereArgs: [selectedTarget.id],
      limit: 1,
    );
    if (missingRows.length != 1 || targetRows.length != 1) {
      throw const BackupRestoreException('曲库已发生变化，请刷新后重新关联', stale: true);
    }
    final currentMissing = MusicDatabase._backupTrackFromRow(
      missingRows.single,
    );
    final currentTarget = MusicDatabase._backupTrackFromRow(targetRows.single);
    if (currentMissing.sourceType != MusicSourceType.unresolved ||
        currentMissing.restoredFrom != missingTrack.restoredFrom ||
        currentMissing.sha1.toLowerCase() != missingTrack.sha1.toLowerCase() ||
        currentMissing.fileSize != missingTrack.fileSize ||
        currentTarget.id != selectedTarget.id ||
        currentTarget.sourceType != selectedTarget.sourceType ||
        currentTarget.sourceId != selectedTarget.sourceId ||
        currentTarget.filePath != selectedTarget.filePath ||
        currentTarget.sha1.toLowerCase() != selectedTarget.sha1.toLowerCase() ||
        currentTarget.fileSize != selectedTarget.fileSize ||
        currentTarget.modifiedAt != selectedTarget.modifiedAt ||
        currentTarget.fileModifiedMicros != selectedTarget.fileModifiedMicros ||
        currentTarget.pickCode != selectedTarget.pickCode ||
        currentTarget.parentId != selectedTarget.parentId) {
      throw const BackupRestoreException('歌曲来源已发生变化，请重新选择并核对曲目', stale: true);
    }

    final oldReference = await txn.query(
      'restored_track_reference',
      where: 'mapped_id = ?',
      whereArgs: [missingTrack.id],
      limit: 1,
    );
    if (oldReference.isNotEmpty) {
      final reference = RestoredTrackReference(
        libraryId: MusicDatabase._backupText(
          oldReference.single,
          'origin_library_id',
        ),
        trackId: MusicDatabase._backupText(
          oldReference.single,
          'origin_track_id',
        ),
        knownOrigin: RestoredTrackOrigin.tryDecode(
          oldReference.single['known_origin_json'] as String?,
        ),
      );
      if (reference != _referenceForOrigin(missingTrack.restoredFrom!)) {
        throw const BackupRestoreException('恢复歌曲身份已发生变化，请修复曲库后重试');
      }
    }

    // Repoint link tables before deleting the placeholder row. Duplicate
    // playlist/favorite links collapse under their existing primary keys;
    // play history combines counts and keeps the latest saved position.
    await MusicDatabase._migrateTrackLinks(txn, {
      missingTrack.id: selectedTarget.id,
    });
    await txn.delete(
      'restored_track_reference',
      where: 'mapped_id = ?',
      whereArgs: [missingTrack.id],
    );
    await txn.delete(
      'music_track',
      where: 'id = ? AND source_type = ?',
      whereArgs: [missingTrack.id, MusicSourceType.unresolved.name],
    );
  });
}
