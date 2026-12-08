import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:tuneberth/core/backup/backup_restore_identity.dart';
import 'package:tuneberth/core/storage/music_database.dart';
import 'package:tuneberth/core/storage/music_database_restore.dart';
import 'package:tuneberth/core/storage/music_database_snapshot.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';

const _library = '11111111111111111111111111111111';
const _otherLibrary = '22222222222222222222222222222222';
const _unknown = RestoredTrackReference(
  libraryId: _library,
  trackId: 'deleted:session-only',
);
const _localOrigin = RestoredTrackOrigin(
  libraryId: _library,
  trackId: 'local:one',
  sourceType: MusicSourceType.local,
);
const _known = RestoredTrackReference(
  libraryId: _library,
  trackId: 'local:one',
  knownOrigin: _localOrigin,
);
const _local = MusicTrack(
  id: 'local:one',
  sourceId: '/never-opened/song.flac',
  sourceType: MusicSourceType.local,
  title: 'Known metadata without permission',
  filePath: '/never-opened/song.flac',
);

MusicDatabaseBackupSnapshot _incoming({
  List<MusicTrack> tracks = const [],
  Map<String, RestoredTrackReference> references = const {},
}) => MusicDatabaseBackupSnapshot(
  catalogRevision: 0,
  localRevision: 0,
  tracks: [
    for (final track in tracks)
      BackupTrackRecord(track: track, updatedAtMillis: 100),
  ],
  favorites: const [],
  playlists: const [],
  playlistItems: const [],
  history: const [],
  localRoots: null,
  reservedIdentityIds: const {},
  trackReferences: references,
);

void main() {
  group('RestoredTrackReference', () {
    test('unknown origin stays unknown through strict JSON round-trip', () {
      expect(_unknown.toJson(), {
        'libraryId': _library,
        'trackId': 'deleted:session-only',
        'knownOrigin': null,
      });
      final decoded = RestoredTrackReference.fromJson(
        jsonDecode(jsonEncode(_unknown.toJson())),
      );
      expect(decoded, _unknown);
      expect(decoded.hashCode, _unknown.hashCode);
      expect(decoded.knownOrigin, isNull);
      expect(
        decoded.mappedId,
        backupRestoredTrackId(_library, 'deleted:session-only'),
      );
    });

    test(
      'merges source knowledge and conservatively retains a pinned flag',
      () {
        const unknown = RestoredTrackReference(
          libraryId: _library,
          trackId: 'local:one',
        );
        const pinned = RestoredTrackReference(
          libraryId: _library,
          trackId: 'local:one',
          knownOrigin: RestoredTrackOrigin(
            libraryId: _library,
            trackId: 'local:one',
            sourceType: MusicSourceType.local,
            wasLocalIdentityPinned: true,
          ),
        );
        expect(unknown.mergedWith(_known), _known);
        expect(_known.mergedWith(unknown), _known);
        expect(_known.mergedWith(pinned), pinned);
        expect(pinned.mergedWith(_known), pinned);
        expect(unknown.knownOrigin, isNull);
        expect(_known.knownOrigin!.wasLocalIdentityPinned, isFalse);
      },
    );

    test('rejects conflicting identity or known source type', () {
      for (final other in [
        const RestoredTrackReference(
          libraryId: _otherLibrary,
          trackId: 'local:one',
        ),
        const RestoredTrackReference(libraryId: _library, trackId: 'different'),
        const RestoredTrackReference(
          libraryId: _library,
          trackId: 'local:one',
          knownOrigin: RestoredTrackOrigin(
            libraryId: _library,
            trackId: 'local:one',
            sourceType: MusicSourceType.cloud115,
          ),
        ),
      ]) {
        expect(() => _known.mergedWith(other), throwsFormatException);
      }
    });

    test('rejects malformed, ambiguous and mismatching reference JSON', () {
      for (final value in <Object?>[
        null,
        [],
        {..._unknown.toJson()}..remove('knownOrigin'),
        {..._unknown.toJson(), 'extra': true},
        {..._unknown.toJson(), 'libraryId': '$_library\n'},
        {
          ..._unknown.toJson(),
          'libraryId': _library.toUpperCase().replaceFirst('1', 'A'),
        },
        {..._unknown.toJson(), 'trackId': ''},
        {..._unknown.toJson(), 'trackId': List.filled(513, 'a').join()},
        {..._unknown.toJson(), 'trackId': String.fromCharCode(0xd800)},
        {..._unknown.toJson(), 'knownOrigin': _localOrigin.toJson()},
        {
          ..._known.toJson(),
          'knownOrigin': {..._localOrigin.toJson(), 'sourceType': 'unresolved'},
        },
      ]) {
        expect(
          () => RestoredTrackReference.fromJson(value),
          throwsFormatException,
        );
      }
    });

    test('snapshot maps freeze their caller-owned inputs', () {
      final source = {'session-only': _unknown};
      final backup = _incoming(references: source);
      final session = MusicDatabaseSessionSnapshot(
        tracks: const [],
        trackReferences: source,
      );
      source.clear();
      expect(backup.trackReferences, {'session-only': _unknown});
      expect(session.trackReferences, {'session-only': _unknown});
      expect(() => backup.trackReferences.clear(), throwsUnsupportedError);
      expect(() => session.trackReferences.clear(), throwsUnsupportedError);
      expect(() => session.tracks.clear(), throwsUnsupportedError);
    });
  });

  group('persistent restored track references', () {
    late Directory directory;
    late String path;
    late MusicDatabase database;
    late Database raw;
    final connections = <MusicDatabase>[];
    final rawConnections = <Database>[];
    var nonce = 0;
    var digest = 0;

    Future<MusicDatabase> open() async {
      final connection = await MusicDatabase.open(customPath: path);
      connections.add(connection);
      return connection;
    }

    Future<Database> openRaw() async {
      final connection = await databaseFactoryFfi.openDatabase(
        path,
        options: OpenDatabaseOptions(
          singleInstance: false,
          onConfigure: (db) async {
            await db.execute('PRAGMA foreign_keys = ON');
            await db.execute('PRAGMA busy_timeout = 0');
          },
        ),
      );
      rawConnections.add(connection);
      return connection;
    }

    setUp(() async {
      directory = await Directory.systemTemp.createTemp('restored-reference-');
      path = p.join(directory.path, 'library.db');
      database = await open();
      raw = await openRaw();
    });

    tearDown(() async {
      for (final connection in rawConnections.reversed) {
        await connection.close();
      }
      rawConnections.clear();
      for (final connection in connections.reversed) {
        await connection.close();
      }
      connections.clear();
      await directory.delete(recursive: true);
    });

    Future<BackupRestoreDatabaseRequest> request({
      MusicDatabaseBackupSnapshot? incoming,
      Map<String, RestoredTrackReference> references = const {},
      String library = _library,
    }) async {
      final snapshot = await database.getBackupSnapshot();
      final lease =
          (await database.getBackupRestoreMaintenance()).activeLease ??
          await database.acquireBackupRestoreMaintenance(
            bootId: 'test-boot',
            connectionId: 'reference-test',
            nonce: 'n${nonce++}',
          );
      return BackupRestoreDatabaseRequest(
        archiveDigest: (++digest).toRadixString(16).padLeft(64, '0'),
        sourceLibraryId: library,
        incoming: incoming ?? _incoming(),
        expectedCatalogRevision: snapshot.catalogRevision,
        expectedLocalRevision: snapshot.localRevision,
        preferencesPayload: '{"deterministic":"target"}',
        maintenanceLease: lease,
        trackReferences: references,
      );
    }

    Future<void> finish(BackupRestoreDatabaseRequest accepted) async {
      await database.completeBackupRestore(
        accepted.archiveDigest,
        maintenanceLease: accepted.maintenanceLease,
      );
      await database.releaseBackupRestoreMaintenance(accepted.maintenanceLease);
    }

    test(
      'trackless request and incoming references commit with the journal',
      () async {
        final before = await database.getBackupSnapshot();
        final accepted = await request(
          incoming: _incoming(references: {'archived-known': _known}),
          references: {'legacy-session-id': _unknown},
        );
        final receipt = await database.commitBackupRestore(accepted);
        expect(receipt.addedTracks, 0);
        expect(receipt.preferencesPending, isTrue);
        final snapshot = await database.getBackupSnapshot();
        expect(snapshot.tracks, isEmpty);
        expect(snapshot.catalogRevision, greaterThan(before.catalogRevision));
        expect(snapshot.trackReferences, {
          _known.mappedId: _known,
          _unknown.mappedId: _unknown,
        });
        expect(snapshot.reservedIdentityIds, isEmpty);
        expect(await database.getPendingBackupRestore(), isNotNull);
        await finish(accepted);
        final ordinary = await database.captureSessionRestoration();
        expect(ordinary.tracks, isEmpty);
        expect(ordinary.trackReferences, snapshot.trackReferences);
        expect(() => ordinary.trackReferences.clear(), throwsUnsupportedError);
      },
    );

    test(
      'ordinary session capture blocks maintenance and pending journals',
      () async {
        final accepted = await request(references: {'missing': _unknown});
        await expectLater(
          database.captureSessionRestoration(),
          throwsA(isA<BackupRestoreException>()),
        );
        await database.commitBackupRestore(accepted);
        await database.releaseBackupRestoreMaintenance(
          accepted.maintenanceLease,
        );
        await expectLater(
          database.captureSessionRestoration(),
          throwsA(isA<BackupRestoreException>()),
        );
        final lease = await database.acquireBackupRestoreMaintenance(
          bootId: 'test-boot',
          connectionId: 'reference-test',
          nonce: 'recover${nonce++}',
        );
        await database.completeBackupRestore(
          accepted.archiveDigest,
          maintenanceLease: lease,
        );
        final prepared = await database.captureGraphPreparation(lease);
        expect(prepared.trackReferences, {_unknown.mappedId: _unknown});
        expect(() => prepared.trackReferences.clear(), throwsUnsupportedError);
        await database.releaseBackupRestoreMaintenance(lease);
        expect((await database.captureSessionRestoration()).trackReferences, {
          _unknown.mappedId: _unknown,
        });
      },
    );

    test(
      'reference survives music deletion and a second-library import',
      () async {
        final accepted = await request(incoming: _incoming(tracks: [_local]));
        await database.commitBackupRestore(accepted);
        await finish(accepted);
        await database.deleteTracksBySource(MusicSourceType.unresolved);
        final backup = await database.getBackupSnapshot();
        expect(backup.tracks, isEmpty);
        expect(backup.trackReferences, {_known.mappedId: _known});

        final secondPath = p.join(directory.path, 'second.db');
        final second = await MusicDatabase.open(customPath: secondPath);
        connections.add(second);
        final before = await second.getBackupSnapshot();
        final lease = await second.acquireBackupRestoreMaintenance(
          bootId: 'other-boot',
          connectionId: 'second',
          nonce: 'first',
        );
        await second.commitBackupRestore(
          BackupRestoreDatabaseRequest(
            archiveDigest: 'a' * 64,
            sourceLibraryId: _otherLibrary,
            incoming: backup,
            expectedCatalogRevision: before.catalogRevision,
            expectedLocalRevision: before.localRevision,
            preferencesPayload: '{}',
            maintenanceLease: lease,
          ),
        );
        expect((await second.getBackupSnapshot()).trackReferences, {
          _known.mappedId: _known,
        });
        expect(await second.getTrackById(_known.mappedId), isNull);
      },
    );

    test('later complete song metadata fills an unknown reference without granting access', () async {
      const unknown = RestoredTrackReference(
        libraryId: _library,
        trackId: 'local:one',
      );
      final first = await request(references: {'missing': unknown});
      await database.commitBackupRestore(first);
      await finish(first);
      final second = await request(incoming: _incoming(tracks: [_local]));
      await database.commitBackupRestore(second);
      await finish(second);
      final snapshot = await database.captureSessionRestoration();
      expect(snapshot.trackReferences, {_known.mappedId: _known});
      expect(snapshot.tracks.single.id, _known.mappedId);
      expect(snapshot.tracks.single.needsRelink, isTrue);
      expect(snapshot.tracks.single.isLocal, isFalse);
      expect(snapshot.tracks.single.localIdentityPinned, isFalse);
    });

    test(
      'repeated snapshots retain a later local pin as knowledge only',
      () async {
        final first = await request(incoming: _incoming(tracks: [_local]));
        await database.commitBackupRestore(first);
        await finish(first);
        final second = await request(
          incoming: _incoming(
            tracks: [_local.copyWith(localIdentityPinned: true)],
          ),
        );
        await database.commitBackupRestore(second);
        await finish(second);
        final third = await request(incoming: _incoming(tracks: [_local]));
        await database.commitBackupRestore(third);
        await finish(third);
        final snapshot = await database.getBackupSnapshot();
        expect(
          snapshot
              .trackReferences[_known.mappedId]!
              .knownOrigin!
              .wasLocalIdentityPinned,
          isTrue,
        );
        expect(snapshot.tracks.single.track.localIdentityPinned, isFalse);
        expect(snapshot.reservedIdentityIds, isEmpty);
      },
    );

    test(
      'inconsistent incoming keys or origins roll back every mutation',
      () async {
        final accepted = await request(
          incoming: _incoming(
            tracks: [_local],
            references: {'local:one': _unknown},
          ),
        );
        final before = await database.getBackupSnapshot();
        await expectLater(
          database.commitBackupRestore(accepted),
          throwsFormatException,
        );
        final after = await database.getBackupSnapshot();
        expect(after.tracks, isEmpty);
        expect(after.trackReferences, before.trackReferences);
        expect(after.catalogRevision, before.catalogRevision);
        expect(
          await database.getBackupRestoreReceipt(accepted.archiveDigest),
          isNull,
        );
        expect(
          (await database.getBackupRestoreMaintenance()).activeLease,
          accepted.maintenanceLease,
        );
      },
    );

    test(
      'conflicting known source cannot replace a stored reference',
      () async {
        final first = await request(references: {'one': _known});
        await database.commitBackupRestore(first);
        await finish(first);
        const cloud = RestoredTrackReference(
          libraryId: _library,
          trackId: 'local:one',
          knownOrigin: RestoredTrackOrigin(
            libraryId: _library,
            trackId: 'local:one',
            sourceType: MusicSourceType.cloud115,
          ),
        );
        final second = await request(references: {'one': cloud});
        final before = await database.getBackupSnapshot();
        await expectLater(
          database.commitBackupRestore(second),
          throwsFormatException,
        );
        final after = await database.getBackupSnapshot();
        expect(after.trackReferences, {_known.mappedId: _known});
        expect(after.catalogRevision, before.catalogRevision);
        expect(
          await database.getBackupRestoreReceipt(second.archiveDigest),
          isNull,
        );
      },
    );

    test(
      'reference cannot claim an ordinary playable row with the mapped ID',
      () async {
        await database.upsertTracks([_local.copyWith(id: _unknown.mappedId)]);
        final accepted = await request(references: {'missing': _unknown});
        final revision = await database.getCatalogRevision();
        await expectLater(
          database.commitBackupRestore(accepted),
          throwsFormatException,
        );
        expect(await database.getCatalogRevision(), revision);
        expect(
          (await database.getTrackById(_unknown.mappedId))!.isLocal,
          isTrue,
        );
        expect((await database.getBackupSnapshot()).trackReferences, isEmpty);
      },
    );

    test(
      'ordinary upsert cannot turn an existing reference into playable media',
      () async {
        final accepted = await request(references: {'missing': _unknown});
        await database.commitBackupRestore(accepted);
        await finish(accepted);
        await expectLater(
          database.upsertTracks([_local.copyWith(id: _unknown.mappedId)]),
          throwsFormatException,
        );
        expect(await database.getAllTracks(), isEmpty);
        expect((await database.captureSessionRestoration()).trackReferences, {
          _unknown.mappedId: _unknown,
        });
      },
    );

    test('reference writes are fenced and advance catalog invalidation after release', () async {
      final accepted = await request(references: {'missing': _unknown});
      await expectLater(
        raw.insert('restored_track_reference', {
          'mapped_id': _unknown.mappedId,
          'origin_library_id': _library,
          'origin_track_id': _unknown.trackId,
        }),
        throwsA(isA<DatabaseException>()),
      );
      await database.commitBackupRestore(accepted);
      await expectLater(
        raw.delete('restored_track_reference'),
        throwsA(isA<DatabaseException>()),
      );
      await finish(accepted);
      final revision = await database.getCatalogRevision();
      await raw.delete('restored_track_reference');
      expect(await database.getCatalogRevision(), greaterThan(revision));
    });

    for (final corruption in [
      {'mapped_id': 'restore:wrong'},
      {'known_origin_json': '{"private":"secret"}'},
      {'origin_library_id': '$_library\n'},
    ]) {
      test(
        'captures reject corrupt reference ${corruption.keys.single}',
        () async {
          final accepted = await request(references: {'missing': _unknown});
          await database.commitBackupRestore(accepted);
          await finish(accepted);
          await raw.update('restored_track_reference', corruption);
          final before = await raw.query('restored_track_reference');
          final safeFailure = isA<FormatException>().having(
            (error) => error.message,
            'fixed public failure',
            '曲库备份数据无效，请修复数据后重试',
          );
          await expectLater(database.getBackupSnapshot(), throwsA(safeFailure));
          await expectLater(
            database.captureSessionRestoration(),
            throwsA(safeFailure),
          );
          expect(await raw.query('restored_track_reference'), before);
        },
      );
    }

    test(
      'captures reject an ordinary row injected at a reserved mapped ID',
      () async {
        final accepted = await request(references: {'missing': _unknown});
        await database.commitBackupRestore(accepted);
        await finish(accepted);
        await raw.insert('music_track', {
          'id': _unknown.mappedId,
          'source_id': '/never-opened/new.flac',
          'source_type': 'local',
          'title': 'A different file',
          'updated_at': 1,
        });
        await expectLater(
          database.captureSessionRestoration(),
          throwsFormatException,
        );
        await expectLater(database.getBackupSnapshot(), throwsFormatException);
      },
    );

    test(
      'request references are frozen before an asynchronous transaction wait',
      () async {
        final mutable = {'original': _unknown};
        final accepted = await request(references: mutable);
        await raw.execute('BEGIN IMMEDIATE');
        final committing = database.commitBackupRestore(accepted);
        mutable
          ..clear()
          ..['late'] = _known;
        await raw.execute('COMMIT');
        await committing;
        expect((await database.getBackupSnapshot()).trackReferences, {
          _unknown.mappedId: _unknown,
        });
        await finish(accepted);
      },
    );

    test(
      'a repeated reference-only merge does not advance catalog revision',
      () async {
        final first = await request(references: {'first-alias': _unknown});
        await database.commitBackupRestore(first);
        await finish(first);
        final revision = await database.getCatalogRevision();
        final second = await request(references: {'second-alias': _unknown});
        await database.commitBackupRestore(second);
        await finish(second);
        expect(await database.getCatalogRevision(), revision);
        final captured = await database.captureSessionRestoration();
        expect(captured.trackReferences, {_unknown.mappedId: _unknown});
        expect(await database.getCatalogRevision(), revision);
      },
    );

    test(
      'same-source aliases merge one reference and conservative pin knowledge',
      () async {
        final id = _known.mappedId;
        final pinned = _local.copyWith(
          id: id,
          sourceType: MusicSourceType.unresolved,
          restoredFrom: const RestoredTrackOrigin(
            libraryId: _library,
            trackId: 'local:one',
            sourceType: MusicSourceType.local,
            wasLocalIdentityPinned: true,
          ),
        );
        final accepted = await request(
          incoming: _incoming(tracks: [_local, pinned]),
        );
        final receipt = await database.commitBackupRestore(accepted);
        await finish(accepted);
        expect(receipt.addedTracks, 1);
        final snapshot = await database.getBackupSnapshot();
        expect(snapshot.tracks, hasLength(1));
        expect(snapshot.trackReferences, hasLength(1));
        expect(
          snapshot.trackReferences[id]!.knownOrigin!.wasLocalIdentityPinned,
          isTrue,
        );
        expect(
          snapshot.tracks.single.track.restoredFrom!.wasLocalIdentityPinned,
          isTrue,
        );
        expect(snapshot.tracks.single.track.localIdentityPinned, isFalse);
      },
    );

    test(
      'a stale catalog snapshot does not persist trackless references',
      () async {
        final accepted = await request(references: {'missing': _unknown});
        // Release admission for a normal edit, then submit a fresh capability
        // with the original request's now-stale frozen revisions.
        await database.releaseBackupRestoreMaintenance(
          accepted.maintenanceLease,
        );
        await database.upsertTracks([_local]);
        final lease = await database.acquireBackupRestoreMaintenance(
          bootId: 'test-boot',
          connectionId: 'reference-test',
          nonce: 'stale${nonce++}',
        );
        final stale = BackupRestoreDatabaseRequest(
          archiveDigest: accepted.archiveDigest,
          sourceLibraryId: accepted.sourceLibraryId,
          incoming: accepted.incoming,
          expectedCatalogRevision: accepted.expectedCatalogRevision,
          expectedLocalRevision: accepted.expectedLocalRevision,
          preferencesPayload: accepted.preferencesPayload,
          maintenanceLease: lease,
          trackReferences: accepted.trackReferences,
        );
        await expectLater(
          database.commitBackupRestore(stale),
          throwsA(
            isA<BackupRestoreException>().having(
              (error) => error.stale,
              'stale',
              isTrue,
            ),
          ),
        );
        expect((await database.getBackupSnapshot()).trackReferences, isEmpty);
        expect(await database.getPendingBackupRestore(), isNull);
        expect(
          (await database.getBackupRestoreMaintenance()).activeLease,
          lease,
        );
      },
    );

    for (final corruption in <({String name, String column, Object? value})>[
      (name: 'integer', column: 'duration_ms', value: 'private-duration'),
      (
        name: 'text',
        column: 'title',
        value: Uint8List.fromList([115, 101, 99, 114, 101, 116]),
      ),
      (name: 'identity', column: 'id', value: null),
    ]) {
      test(
        'identity captures and merge safely reject corrupt ${corruption.name} rows',
        () async {
          await database.upsertTracks([
            _local.copyWith(
              id: _known.mappedId,
              sourceType: MusicSourceType.unresolved,
              restoredFrom: _localOrigin,
            ),
          ]);
          await raw.update('music_track', {
            corruption.column: corruption.value,
          });
          Future<Map<String, Object?>> contentState() async => {
            'tracks': await raw.query('music_track'),
            'references': await raw.query('restored_track_reference'),
            'catalog': await raw.query('library_catalog_state'),
            'local': await raw.query('local_library_state'),
          };
          final before = await contentState();
          final safeFailure = isA<FormatException>().having(
            (error) => error.message,
            'fixed public failure',
            '曲库备份数据无效，请修复数据后重试',
          );
          await expectLater(
            database.captureSessionRestoration(),
            throwsA(safeFailure),
          );
          expect(await contentState(), before);

          final lease = await database.acquireBackupRestoreMaintenance(
            bootId: 'test-boot',
            connectionId: 'reference-test',
            nonce: 'corrupt${nonce++}',
          );
          await expectLater(
            database.captureGraphPreparation(lease),
            throwsA(safeFailure),
          );
          expect(await contentState(), before);
          expect(
            (await database.getBackupRestoreMaintenance()).activeLease,
            lease,
          );
          await database.releaseBackupRestoreMaintenance(lease);

          // The normal upsert enters the reference merge after its staged row
          // insert. A strict read failure must roll back that row and revision.
          await expectLater(
            database.upsertTracks([_local.copyWith(id: 'local:unrelated')]),
            throwsA(safeFailure),
          );
          expect(await contentState(), before);
          expect(
            (await database.getBackupRestoreMaintenance()).blocked,
            isFalse,
          );
        },
      );
    }

    test('v7 migration backfills unresolved provenance without advancing revisions', () async {
      final restored = _local.copyWith(
        id: _known.mappedId,
        sourceType: MusicSourceType.unresolved,
        restoredFrom: _localOrigin,
      );
      await database.upsertTracks([restored]);
      await database.setFavorite(restored.id, true);
      final before = await database.getBackupSnapshot();
      await database.close();
      connections.remove(database);
      // Reconstruct real v7: this table and its own triggers did not exist.
      await raw.execute('DROP TABLE track_metadata_override');
      await raw.execute('DROP TABLE restored_track_reference');
      expect(
        await raw.query(
          'sqlite_master',
          where: 'name = ? OR tbl_name = ?',
          whereArgs: ['track_metadata_override', 'track_metadata_override'],
        ),
        isEmpty,
      );
      await raw.execute('PRAGMA user_version = 7');
      database = await open();
      final after = await database.getBackupSnapshot();
      expect(after.catalogRevision, before.catalogRevision);
      expect(after.localRevision, before.localRevision);
      expect(after.tracks.single.track.restoredFrom, _localOrigin);
      expect(after.favorites.single.trackId, restored.id);
      expect(after.trackReferences, {_known.mappedId: _known});
      expect(
        (await raw.rawQuery('PRAGMA user_version')).single.values.single,
        9,
      );
      final gates = await raw.rawQuery(
        "SELECT name FROM sqlite_master WHERE type = 'trigger' AND name LIKE 'restore_fence_restored_track_reference_%'",
      );
      expect(gates, hasLength(3));
      expect(after.metadataOverrides, isEmpty);
    });
  });
}
