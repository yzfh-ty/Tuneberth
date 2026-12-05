import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
// sqflite's public setter requires its internal factory marker even when the
// wrapper delegates every actual database operation to the real FFI factory.
// ignore: depend_on_referenced_packages, implementation_imports
import 'package:sqflite_common/src/factory.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:tuneberth/core/backup/backup_archive.dart';
import 'package:tuneberth/core/backup/backup_restore_service.dart';
import 'package:tuneberth/core/storage/app_preferences.dart';
import 'package:tuneberth/core/storage/app_preferences_snapshot.dart';
import 'package:tuneberth/core/storage/music_database.dart';
import 'package:tuneberth/core/storage/music_database_snapshot.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/playback/domain/crossfade_control.dart';
import 'package:tuneberth/features/playback/domain/equalizer_settings.dart';
import 'package:tuneberth/features/playback/domain/replay_gain_settings.dart';

/// Faults only the response after the real SQLite transaction has committed.
/// The production callback and all statements run on the actual FFI database.
final class _ResponseFaults {
  bool loseAcquire = false;
  bool loseRelease = false;
  bool loseConfirmation = false;
  int lostResponses = 0;

  void afterCommit(Object? value) {
    if (value is BackupRestoreMaintenanceLease && loseAcquire) {
      loseAcquire = false;
      loseConfirmation = true;
    } else if (value is BackupRestoreMaintenanceState &&
        value.activeLease == null &&
        loseRelease) {
      loseRelease = false;
      loseConfirmation = true;
    } else if (value is BackupRestoreMaintenanceState && loseConfirmation) {
      loseConfirmation = false;
    } else {
      return;
    }
    lostResponses++;
    throw StateError('Injected private SQLite response failure');
  }
}

final class _FaultFactory implements SqfliteDatabaseFactory {
  _FaultFactory(this.delegate, this.faults);

  final DatabaseFactory delegate;
  final _ResponseFaults faults;

  @override
  Future<Database> openDatabase(
    String path, {
    OpenDatabaseOptions? options,
  }) async => _FaultDatabase(
    await delegate.openDatabase(path, options: options),
    faults,
  );

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Unexpected factory call: ${invocation.memberName}');
}

final class _FaultDatabase implements Database {
  _FaultDatabase(this.delegate, this.faults);

  final Database delegate;
  final _ResponseFaults faults;

  @override
  Future<T> transaction<T>(
    Future<T> Function(Transaction txn) action, {
    bool? exclusive,
  }) async {
    final value = await delegate.transaction(action, exclusive: exclusive);
    faults.afterCommit(value);
    return value;
  }

  @override
  Future<List<Map<String, Object?>>> query(
    String table, {
    bool? distinct,
    List<String>? columns,
    String? where,
    List<Object?>? whereArgs,
    String? groupBy,
    String? having,
    String? orderBy,
    int? limit,
    int? offset,
  }) => delegate.query(
    table,
    distinct: distinct,
    columns: columns,
    where: where,
    whereArgs: whereArgs,
    groupBy: groupBy,
    having: having,
    orderBy: orderBy,
    limit: limit,
    offset: offset,
  );

  @override
  Future<void> close() => delegate.close();

  @override
  bool get isOpen => delegate.isOpen;

  @override
  String get path => delegate.path;

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Unexpected database call: ${invocation.memberName}');
}

BackupArchive _archive() => BackupArchive(
  sourceLibraryId: '0123456789abcdef0123456789abcdef',
  createdAtMillis: 1,
  database: MusicDatabaseBackupSnapshot(
    catalogRevision: 0,
    localRevision: 0,
    tracks: const [
      BackupTrackRecord(
        track: MusicTrack(
          id: 'local:original',
          sourceId: '/old/original.flac',
          sourceType: MusicSourceType.local,
          title: '保留的曲目',
          filePath: '/old/original.flac',
        ),
        updatedAtMillis: 1,
      ),
    ],
    favorites: const [],
    playlists: const [],
    playlistItems: const [],
    history: const [],
    localRoots: const [],
    reservedIdentityIds: const {},
  ),
  preferences: AppPreferencesSnapshot(
    themeMode: ThemeMode.light,
    volume: 0.4,
    muted: false,
    playbackMode: 'repeatAll',
    playbackRate: 1,
    equalizer: EqualizerSettings(),
    replayGain: ReplayGainSettings(),
    crossfade: const CrossfadeSettings(),
    lyricOffsetsMs: const {},
    playbackSession: null,
  ),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  Directory? directory;
  late MusicDatabase database;
  late MusicDatabase observer;
  DatabaseFactory? originalFactory;
  final connections = <MusicDatabase>[];
  late _ResponseFaults faults;
  late BackupRestoreService service;

  setUp(() async {
    // Initialize MusicDatabase's platform factory before installing a wrapper.
    final initialize = await MusicDatabase.openInMemory();
    await initialize.close();
    originalFactory = databaseFactory;
    faults = _ResponseFaults();
    final createdDirectory = await Directory.systemTemp.createTemp(
      'restore_uncertain_',
    );
    directory = createdDirectory;
    final path = p.join(createdDirectory.path, 'library.sqlite');
    databaseFactory = _FaultFactory(originalFactory!, faults);
    database = await MusicDatabase.open(customPath: path);
    connections.add(database);
    databaseFactory = originalFactory!;
    observer = await MusicDatabase.open(customPath: path);
    connections.add(observer);
    SharedPreferences.setMockInitialValues({});
    service = BackupRestoreService(
      database: database,
      preferences: await AppPreferences.load(),
    );
  });

  tearDown(() async {
    final restoreFactory = originalFactory;
    if (restoreFactory != null) databaseFactory = restoreFactory;
    for (final connection in connections.reversed) {
      await connection.close();
    }
    connections.clear();
    await directory?.delete(recursive: true);
    directory = null;
  });

  test(
    'lost acquire and confirmation retain exact attempt for cleanup',
    () async {
      final preview = await service.preview(_archive());
      faults.loseAcquire = true;
      await expectLater(
        service.apply(preview),
        throwsA(isA<BackupRestoreException>()),
      );
      expect(faults.lostResponses, 2);
      final acquired =
          (await observer.getBackupRestoreMaintenance()).activeLease!;
      expect(acquired.generation, 1);
      expect(await observer.getPendingBackupRestore(), isNull);
      expect((await observer.getBackupSnapshot()).tracks, isEmpty);

      expect(await service.recoverPending(), isNull);
      expect((await observer.getBackupRestoreMaintenance()).blocked, isFalse);
      final next = await observer.acquireBackupRestoreMaintenance(
        bootId: 'verified-boot',
        connectionId: 'verified-connection',
        nonce: 'after-cleanup',
      );
      expect(next.generation, 2);
      await observer.releaseBackupRestoreMaintenance(next);
      final retry = await service.apply(await service.preview(_archive()));
      expect(retry.preferencesPending, isFalse);
      expect((await observer.getBackupSnapshot()).tracks, hasLength(1));
    },
  );

  test(
    'lost release and confirmation do not acquire a cleanup lease',
    () async {
      final preview = await service.preview(_archive());
      // Acquiring/reading an active capability must still succeed. Only the
      // release's post-commit response and the ensuing confirmation read fail.
      faults.loseRelease = true;
      await expectLater(
        service.apply(preview),
        throwsA(isA<BackupRestoreException>()),
      );
      expect(faults.lostResponses, 2);
      expect((await observer.getBackupRestoreMaintenance()).blocked, isFalse);
      expect(await observer.getPendingBackupRestore(), isNull);
      expect((await observer.getBackupSnapshot()).tracks, hasLength(1));

      expect(await service.recoverPending(), isNull);
      final next = await observer.acquireBackupRestoreMaintenance(
        bootId: 'verified-boot',
        connectionId: 'verified-connection',
        nonce: 'after-lost-release',
      );
      expect(next.generation, 2);
      await observer.releaseBackupRestoreMaintenance(next);
      final replay = await service.apply(await service.preview(_archive()));
      expect(replay.addedTracks, 1);
      expect((await observer.getBackupSnapshot()).tracks, hasLength(1));
    },
  );
}
