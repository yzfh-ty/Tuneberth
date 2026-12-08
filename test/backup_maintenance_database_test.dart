import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:tuneberth/core/storage/music_database.dart';
import 'package:tuneberth/core/storage/music_database_restore.dart';
import 'package:tuneberth/core/storage/music_database_snapshot.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';

const _track = MusicTrack(
  id: 'cloud:one',
  sourceId: 'one',
  sourceType: MusicSourceType.cloud115,
  title: '恢复曲目',
);
const _origin = '11111111111111111111111111111111';
final _digest = List.filled(64, 'a').join();

void main() {
  late Directory directory;
  late String path;
  late MusicDatabase database;
  late MusicDatabase other;
  late Database raw;
  setUp(() async {
    directory = await Directory.systemTemp.createTemp('tuneberth-maintenance-');
    path = p.join(directory.path, 'library.db');
    database = await MusicDatabase.open(customPath: path);
    other = await MusicDatabase.open(customPath: path);
    raw = await databaseFactoryFfi.openDatabase(
      path,
      options: OpenDatabaseOptions(
        singleInstance: false,
        onConfigure: (db) => db.execute('PRAGMA busy_timeout = 0'),
      ),
    );
  });
  tearDown(() async {
    await raw.close();
    await other.close();
    await database.close();
    await directory.delete(recursive: true);
  });
  Future<BackupRestoreMaintenanceLease> acquire([String nonce = 'first']) =>
      database.acquireBackupRestoreMaintenance(
        bootId: 'boot',
        connectionId: 'connection',
        nonce: nonce,
      );
  Future<BackupRestoreDatabaseRequest> request(
    BackupRestoreMaintenanceLease lease,
  ) async {
    final before = await database.getBackupSnapshot();
    return BackupRestoreDatabaseRequest(
      archiveDigest: _digest,
      sourceLibraryId: _origin,
      incoming: MusicDatabaseBackupSnapshot(
        catalogRevision: 0,
        localRevision: 0,
        tracks: const [BackupTrackRecord(track: _track, updatedAtMillis: 1)],
        favorites: const [],
        playlists: const [],
        playlistItems: const [],
        history: const [],
        localRoots: null,
        reservedIdentityIds: const [],
      ),
      expectedCatalogRevision: before.catalogRevision,
      expectedLocalRevision: before.localRevision,
      preferencesPayload: '{}',
      maintenanceLease: lease,
    );
  }

  test(
    'live nonce repeats exact capability, foreign owners cannot steal',
    () async {
      final first = await acquire();
      expect(await acquire(), first);
      expect(
        await other.acquireBackupRestoreMaintenance(
          bootId: 'boot',
          connectionId: 'connection',
          nonce: 'first',
        ),
        first,
      );
      for (final identity in [
        ('new-boot', 'connection', 'first'),
        ('boot', 'other-connection', 'first'),
        ('boot', 'connection', 'other-nonce'),
      ]) {
        await expectLater(
          other.acquireBackupRestoreMaintenance(
            bootId: identity.$1,
            connectionId: identity.$2,
            nonce: identity.$3,
          ),
          throwsA(isA<BackupRestoreException>()),
        );
      }
      expect((await database.getBackupRestoreMaintenance()).activeLease, first);
      expect((await raw.query('backup_restore_maintenance_nonce')).length, 1);
    },
  );

  test(
    'release retires nonce durably and stale release keeps newer lease',
    () async {
      final first = await acquire();
      expect(
        (await other.releaseBackupRestoreMaintenance(first)).blocked,
        false,
      );
      await expectLater(acquire(), throwsA(isA<BackupRestoreException>()));
      final next = await acquire('next');
      expect(next.generation, first.generation + 1);
      expect(next.token, isNot(first.token));
      expect(
        (await other.releaseBackupRestoreMaintenance(first)).activeLease,
        next,
      );
      await expectLater(
        other.requireBackupRestoreMaintenance(first),
        throwsA(isA<BackupRestoreException>()),
      );
      final reopened = await MusicDatabase.open(customPath: path);
      try {
        expect(
          (await reopened.getBackupRestoreMaintenance()).activeLease,
          next,
        );
        await reopened.releaseBackupRestoreMaintenance(next);
        await expectLater(
          reopened.acquireBackupRestoreMaintenance(
            bootId: 'boot',
            connectionId: 'connection',
            nonce: 'first',
          ),
          throwsA(isA<BackupRestoreException>()),
        );
      } finally {
        await reopened.close();
      }
    },
  );

  test(
    'every normal table operation is fenced before a journal exists',
    () async {
      await database.upsertTracks([_track]);
      await database.setFavorite(_track.id, true);
      final playlist = await database.createPlaylistWithTracks('保留歌单', [
        _track.id,
      ]);
      await database.recordPlayback(_track.id);
      final rows = <String, Map<String, Object?>>{
        'music_track': {
          'id': _track.id,
          'source_id': 'one',
          'source_type': 'cloud115',
          'title': 'kept',
          'updated_at': 1,
        },
        'favorite': {'track_id': _track.id, 'created_at': 1},
        'playlist': {
          'id': playlist,
          'name': 'kept',
          'created_at': 1,
          'updated_at': 1,
        },
        'playlist_item': {
          'playlist_id': playlist,
          'track_id': _track.id,
          'position': 0,
        },
        'play_history': {
          'track_id': _track.id,
          'last_position_ms': 0,
          'play_count': 1,
          'last_played_at': 1,
        },
        'local_library_state': {
          'singleton': 1,
          'revision': 0,
          'roots_json': null,
        },
        'local_identity_reservation': {'track_id': 'reserved'},
        'restored_identity_reservation': {
          'origin_library_id': _origin,
          'origin_track_id': 'old',
          'origin_json': const RestoredTrackOrigin(
            libraryId: _origin,
            trackId: 'old',
            sourceType: MusicSourceType.local,
            wasLocalIdentityPinned: true,
          ).encode(),
        },
        'backup_playlist_origin': {
          'origin_library_id': _origin,
          'origin_playlist_id': 9,
          'playlist_id': playlist,
        },
      };
      for (final table in rows.keys.skip(6)) {
        await raw.insert(table, rows[table]!);
      }
      final before = await database.getBackupSnapshot();
      final lease = await acquire();
      for (final entry in rows.entries) {
        for (final operation in <Future<void> Function()>[
          () async {
            await raw.insert(entry.key, entry.value);
          },
          () async {
            await raw.update(entry.key, entry.value);
          },
          () async {
            await raw.delete(entry.key);
          },
        ]) {
          await expectLater(
            operation(),
            throwsA(
              isA<DatabaseException>().having(
                (error) => error.toString(),
                'fence',
                contains('Backup restore requires recovery'),
              ),
            ),
          );
        }
      }
      expect(
        (await database.getBackupSnapshot()).catalogRevision,
        before.catalogRevision,
      );
      await database.releaseBackupRestoreMaintenance(lease);
      await other.createPlaylist('释放后可写入');
    },
  );

  test(
    'commit and completion retain reservation until explicit release',
    () async {
      final lease = await acquire();
      final plan = await request(lease);
      await database.commitBackupRestore(plan);
      expect(
        (await other.getBackupRestoreMaintenance()).pendingDigest,
        _digest,
      );
      await other.completeBackupRestore(_digest, maintenanceLease: lease);
      final state = await database.getBackupRestoreMaintenance();
      expect(state.pendingDigest, isNull);
      expect(state.activeLease, lease);
      await expectLater(
        other.createPlaylist('仍不可写'),
        throwsA(isA<DatabaseException>()),
      );
      await database.releaseBackupRestoreMaintenance(lease);
      await other.createPlaylist('可写');
    },
  );

  test('release preserves journal and fresh capability recovers without merge replay', () async {
    final lease = await acquire();
    await database.commitBackupRestore(await request(lease));
    final revision = await database.getCatalogRevision();
    final released = await database.releaseBackupRestoreMaintenance(lease);
    expect(released.activeLease, isNull);
    expect(released.pendingDigest, _digest);
    expect(released.blocked, true);
    await expectLater(
      other.createPlaylist('被日志阻止'),
      throwsA(isA<DatabaseException>()),
    );
    await expectLater(
      other.completeBackupRestore(_digest, maintenanceLease: lease),
      throwsA(isA<BackupRestoreException>()),
    );
    final next = await acquire('recovery');
    var applied = 0;
    await other.completeBackupRestore(
      _digest,
      maintenanceLease: next,
      applyPreferences: () async {
        applied++;
      },
    );
    await other.completeBackupRestore(
      _digest,
      maintenanceLease: next,
      applyPreferences: () async {
        applied++;
      },
    );
    expect(applied, 1);
    expect(await database.getCatalogRevision(), revision);
  });

  test(
    'preference failure keeps pending journal and exact capability',
    () async {
      final lease = await acquire();
      await database.commitBackupRestore(await request(lease));
      await expectLater(
        other.completeBackupRestore(
          _digest,
          maintenanceLease: lease,
          applyPreferences: () async {
            throw StateError('failed readback');
          },
        ),
        throwsStateError,
      );
      final state = await database.getBackupRestoreMaintenance();
      expect(state.activeLease, lease);
      expect(state.pendingDigest, _digest);
      expect(
        (await database.getBackupRestoreReceipt(_digest))!.preferencesPending,
        true,
      );
    },
  );

  test(
    'revocation waits for accepted preference callback and cannot overtake it',
    () async {
      final lease = await acquire();
      await database.commitBackupRestore(await request(lease));
      final entered = Completer<void>();
      final unblock = Completer<void>();
      final completing = database.completeBackupRestore(
        _digest,
        maintenanceLease: lease,
        applyPreferences: () async {
          entered.complete();
          await unblock.future;
        },
      );
      await entered.future;
      var released = false;
      final release = other.releaseBackupRestoreMaintenance(lease).then((
        state,
      ) {
        released = true;
        return state;
      });
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(released, false);
      unblock.complete();
      await completing;
      expect((await release).blocked, false);
    },
  );

  test('queued old commit loses to atomic revocation on independent connection', () async {
    final lease = await acquire();
    final plan = await request(lease);
    late Future<void> delayed;
    var settled = false;
    await raw.transaction((txn) async {
      // The trusted release operation is serialized by the same SQLite write
      // lock, while the old UI request has already reached another connection.
      await txn.delete('backup_restore_maintenance');
      delayed =
          expectLater(
            other.commitBackupRestore(plan),
            throwsA(
              isA<BackupRestoreException>().having(
                (e) => e.stale,
                'stale',
                true,
              ),
            ),
          ).whenComplete(() {
            settled = true;
          });
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(settled, false);
    });
    await delayed;
    expect(await database.getAllTracks(), isEmpty);
    expect(await database.getPendingBackupRestore(), isNull);
    final next = await acquire('next');
    expect(next.generation, lease.generation + 1);
    await database.commitBackupRestore(await request(next));
  });

  test('late merge failure rolls back capability removal', () async {
    final lease = await acquire();
    await raw.execute(
      '''CREATE TRIGGER injected_failure BEFORE INSERT ON backup_restore_pending
      BEGIN SELECT RAISE(ABORT, 'injected failure'); END''',
    );
    await expectLater(
      other.commitBackupRestore(await request(lease)),
      throwsA(isA<DatabaseException>()),
    );
    expect((await database.getBackupRestoreMaintenance()).activeLease, lease);
    expect(await database.getAllTracks(), isEmpty);
    expect(await database.getPendingBackupRestore(), isNull);
  });

  test(
    'bounded nonce ledger refuses new acquire without evicting retired IDs',
    () async {
      await raw.transaction((txn) async {
        final batch = txn.batch();
        for (var i = 0; i < backupRestoreMaintenanceNonceLimit; i++) {
          batch.insert('backup_restore_maintenance_nonce', {
            'boot_id': 'boot',
            'connection_id': 'connection',
            'nonce': 'retired-$i',
            'generation': i + 1,
          });
        }
        await batch.commit(noResult: true);
        await txn.update('backup_restore_maintenance_state', {
          'generation': backupRestoreMaintenanceNonceLimit,
        });
      });
      await expectLater(
        acquire('fresh'),
        throwsA(isA<BackupRestoreException>()),
      );
      expect(
        (await raw.query('backup_restore_maintenance_nonce')).length,
        backupRestoreMaintenanceNonceLimit,
      );
      expect(
        (await database.getBackupRestoreMaintenance()).activeLease,
        isNull,
      );
      await expectLater(
        acquire('retired-0'),
        throwsA(isA<BackupRestoreException>()),
      );
    },
  );

  test('real v6 migration preserves pending journal and revisions', () async {
    final lease = await acquire();
    await database.commitBackupRestore(await request(lease));
    await database.releaseBackupRestoreMaintenance(lease);
    final before = await database.getBackupSnapshot();
    await raw.transaction((txn) async {
      await txn.execute('DROP TABLE track_metadata_override');
      await txn.execute('DROP TABLE restored_track_reference');
      for (final table in [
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
        for (final action in ['INSERT', 'UPDATE', 'DELETE']) {
          final name = 'restore_fence_${table}_${action.toLowerCase()}';
          await txn.execute('DROP TRIGGER $name');
          await txn.execute(
            '''CREATE TRIGGER $name BEFORE $action ON $table
            WHEN EXISTS(SELECT 1 FROM backup_restore_pending)
            BEGIN SELECT RAISE(ABORT, 'Backup restore requires recovery'); END''',
          );
        }
      }
      for (final table in [
        'backup_restore_maintenance',
        'backup_restore_maintenance_state',
        'backup_restore_maintenance_nonce',
      ]) {
        await txn.execute('DROP TABLE $table');
      }
      await txn.execute('PRAGMA user_version = 6');
      expect(
        await txn.query(
          'sqlite_master',
          where: 'name = ? OR tbl_name = ?',
          whereArgs: ['track_metadata_override', 'track_metadata_override'],
        ),
        isEmpty,
      );
    });
    final migrated = await MusicDatabase.open(customPath: path);
    try {
      final after = await migrated.getBackupSnapshot();
      expect(after.catalogRevision, before.catalogRevision);
      expect(after.localRevision, before.localRevision);
      expect(after.metadataOverrides, isEmpty);
      final state = await migrated.getBackupRestoreMaintenance();
      expect(state.activeLease, isNull);
      expect(state.pendingDigest, _digest);
      final recovering = await migrated.acquireBackupRestoreMaintenance(
        bootId: 'new-boot',
        connectionId: 'new-connection',
        nonce: 'recovery',
      );
      expect(recovering.generation, 1);
      await migrated.completeBackupRestore(
        _digest,
        maintenanceLease: recovering,
      );
      await expectLater(
        migrated.createPlaylist('仍在维护'),
        throwsA(isA<DatabaseException>()),
      );
    } finally {
      await migrated.close();
    }
  });
}
