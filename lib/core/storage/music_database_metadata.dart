part of 'music_database.dart';

Future<void> _createMetadataOverrideState(DatabaseExecutor db) async {
  await db.execute('''
    CREATE TABLE track_metadata_override (
      track_id TEXT PRIMARY KEY REFERENCES music_track(id) ON DELETE CASCADE,
      value_json TEXT NOT NULL,
      updated_at INTEGER NOT NULL CHECK(typeof(updated_at) = 'integer' AND updated_at >= 0)
    )
  ''');
  for (final action in const ['INSERT', 'UPDATE', 'DELETE']) {
    await db.execute('''
      CREATE TRIGGER catalog_track_metadata_override_${action.toLowerCase()}
      AFTER $action ON track_metadata_override
      BEGIN
        UPDATE library_catalog_state SET revision = revision + 1 WHERE singleton = 1;
      END
    ''');
    await db.execute('''
      CREATE TRIGGER restore_fence_track_metadata_override_${action.toLowerCase()}
      BEFORE $action ON track_metadata_override
      WHEN EXISTS(SELECT 1 FROM backup_restore_pending)
        OR EXISTS(SELECT 1 FROM backup_restore_maintenance)
      BEGIN
        SELECT RAISE(ABORT, 'Backup restore requires recovery');
      END
    ''');
  }
}

TrackMetadataOverride _metadataOverrideFromRow(Map<String, Object?> row) {
  final id = row['track_id'];
  final value = row['value_json'];
  final updated = row['updated_at'];
  if (id is! String ||
      id.isEmpty ||
      id.length > 512 ||
      value is! String ||
      updated is! int ||
      updated < 0) {
    throw const FormatException('歌曲信息覆盖无效');
  }
  final result = TrackMetadataOverride.decode(value);
  return result;
}

Map<String, TrackMetadataOverride> _activeMetadataOverrides(
  Iterable<Map<String, Object?>> rows,
  Iterable<MusicTrack> tracks, {
  bool includeResets = false,
}) {
  final byId = {for (final track in tracks) track.id: track};
  final result = <String, TrackMetadataOverride>{};
  for (final row in rows) {
    final value = _metadataOverrideFromRow(row);
    final id = row['track_id'] as String;
    final track = byId[id];
    // A source replaced under the same path ID must not inherit prior labels.
    // Keep the bound old record until identity migration, but never project it.
    if (track != null &&
        value.matches(track) &&
        (includeResets || !value.isEmpty)) {
      result[id] = value;
    }
  }
  return result;
}

extension MusicDatabaseMetadata on MusicDatabase {
  Future<void> saveMetadataOverride(
    MusicTrack expectedSource,
    TrackMetadataOverride? expectedOverride,
    TrackMetadataOverride? value,
  ) async {
    if (expectedSource.isTemporary ||
        expectedSource.id.isEmpty ||
        expectedSource.id.length > 512 ||
        expectedSource.fileSize <= 0 ||
        expectedSource.fileSize > TrackMetadataOverride.maximumByteSize ||
        !RegExp(r'^[0-9a-fA-F]{40}$').hasMatch(expectedSource.sha1)) {
      throw const MetadataOverrideConflict();
    }
    expectedOverride?.validate();
    value?.validate();
    if ((expectedOverride != null &&
            !expectedOverride.matches(expectedSource)) ||
        (value != null && !value.matches(expectedSource))) {
      throw const MetadataOverrideConflict();
    }
    await _transaction((txn) async {
      final sources = await txn.query(
        'music_track',
        where: 'id = ?',
        whereArgs: [expectedSource.id],
        limit: 1,
      );
      if (sources.length != 1) throw const MetadataOverrideConflict();
      final source = MusicDatabase._trackFromRow(sources.single);
      if (!sameMetadataEditSource(source, expectedSource)) {
        throw const MetadataOverrideConflict();
      }
      final rows = await txn.query(
        'track_metadata_override',
        where: 'track_id = ?',
        whereArgs: [source.id],
        limit: 1,
      );
      final old = rows.isEmpty ? null : _metadataOverrideFromRow(rows.single);
      final activeOld = old != null && old.matches(source) && !old.isEmpty
          ? old
          : null;
      if (activeOld != expectedOverride) throw const MetadataOverrideConflict();
      final next = value?.isEmpty == true ? null : value;
      if (activeOld == next && (old == null || old.matches(source))) return;
      if (next == null) {
        final reset = TrackMetadataOverride(
          sha1: source.sha1.toLowerCase(),
          byteSize: source.fileSize,
        );
        await txn.insert('track_metadata_override', {
          'track_id': source.id,
          'value_json': reset.encode(),
          'updated_at': DateTime.now().millisecondsSinceEpoch,
        }, conflictAlgorithm: ConflictAlgorithm.replace);
      } else {
        await txn.insert('track_metadata_override', {
          'track_id': source.id,
          'value_json': next.encode(),
          'updated_at': DateTime.now().millisecondsSinceEpoch,
        }, conflictAlgorithm: ConflictAlgorithm.replace);
      }
    });
  }

  Future<MusicTrack?> getEffectiveTrackById(String id) =>
      _transaction((txn) async {
        final sources = await txn.query(
          'music_track',
          where: 'id = ?',
          whereArgs: [id],
          limit: 1,
        );
        if (sources.isEmpty) return null;
        final source = MusicDatabase._trackFromRow(sources.single);
        final rows = await txn.query(
          'track_metadata_override',
          where: 'track_id = ?',
          whereArgs: [id],
        );
        return rows.isEmpty
            ? source
            : _metadataOverrideFromRow(rows.single).apply(source);
      }, exclusive: false);
}

/// Snapshot all source overrides before deleting any alias. Destination user
/// labels win; several migrating aliases use the newest complete override.
Future<void> _migrateMetadataOverrides(
  Transaction txn,
  Map<String, String> migrations,
) async {
  final rows = await txn.query('track_metadata_override');
  final decoded = {
    for (final row in rows)
      row['track_id'] as String: _metadataOverrideFromRow(row),
  };
  for (final id in migrations.keys) {
    await txn.delete(
      'track_metadata_override',
      where: 'track_id = ?',
      whereArgs: [id],
    );
  }
  final sources =
      rows.where((row) => migrations.containsKey(row['track_id'])).toList()
        ..sort((a, b) {
          final time = (b['updated_at'] as int).compareTo(
            a['updated_at'] as int,
          );
          return time != 0
              ? time
              : (a['track_id'] as String).compareTo(b['track_id'] as String);
        });
  final assigned = <String>{};
  for (final row in sources) {
    final oldId = row['track_id'] as String;
    final id = migrations[oldId]!;
    if (assigned.contains(id)) continue;
    final targetRows = await txn.query(
      'music_track',
      where: 'id = ?',
      whereArgs: [id],
      limit: 1,
    );
    if (targetRows.isEmpty) continue;
    final target = MusicDatabase._trackFromRow(targetRows.single);
    final existing = !migrations.containsKey(id) ? decoded[id] : null;
    if (existing?.matches(target) == true) {
      assigned.add(id);
      continue;
    }
    final value = decoded[oldId]!;
    if (!value.matches(target)) continue;
    await txn.insert('track_metadata_override', {
      ...row,
      'track_id': id,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
    assigned.add(id);
  }
}
