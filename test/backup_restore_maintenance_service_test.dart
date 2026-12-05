import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
// Test the real cache and persistence acknowledgements.
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:tuneberth/core/backup/backup_archive.dart';
import 'package:tuneberth/core/backup/backup_restore_service.dart';
import 'package:tuneberth/core/storage/app_preferences.dart';
import 'package:tuneberth/core/storage/app_preferences_snapshot.dart';
import 'package:tuneberth/core/storage/music_database.dart';
import 'package:tuneberth/core/storage/music_database_snapshot.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';

final class _MaintenancePreferencesStore
    extends InMemorySharedPreferencesStore {
  _MaintenancePreferencesStore() : super.empty();

  Future<bool?> Function(String key)? onWrite;
  final writes = <String>[];

  @override
  Future<bool> setValue(String valueType, String key, Object value) async {
    writes.add(key);
    return await onWrite?.call(key) ??
        await super.setValue(valueType, key, value);
  }

  @override
  Future<bool> remove(String key) async {
    writes.add(key);
    return await onWrite?.call(key) ?? await super.remove(key);
  }
}

BackupArchive _archive(AppPreferencesSnapshot preferences) => BackupArchive(
  sourceLibraryId: '0123456789abcdef0123456789abcdef',
  createdAtMillis: 1234,
  database: MusicDatabaseBackupSnapshot(
    catalogRevision: 1,
    localRevision: 0,
    tracks: const [
      BackupTrackRecord(
        track: MusicTrack(
          id: 'local:from-backup',
          sourceId: '/old-device/song.flac',
          sourceType: MusicSourceType.local,
          title: '维护恢复歌曲',
        ),
        updatedAtMillis: 10,
      ),
    ],
    favorites: const [
      BackupFavoriteRecord(trackId: 'local:from-backup', createdAtMillis: 20),
    ],
    playlists: const [
      BackupPlaylistRecord(
        id: 1,
        name: '恢复歌单',
        createdAtMillis: 1,
        updatedAtMillis: 2,
      ),
    ],
    playlistItems: const [],
    history: const [
      BackupHistoryRecord(
        trackId: 'local:from-backup',
        lastPositionMs: 40,
        playCount: 5,
        lastPlayedAtMillis: 30,
      ),
    ],
    localRoots: const [],
    reservedIdentityIds: const {},
  ),
  preferences: preferences,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory directory;
  late String path;
  late MusicDatabase database;
  late MusicDatabase other;
  late AppPreferences preferences;
  late _MaintenancePreferencesStore store;
  late BackupArchive archive;
  var nonce = 0;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    store = _MaintenancePreferencesStore();
    SharedPreferencesStorePlatform.instance = store;
    preferences = await AppPreferences.load();
    await preferences.setVolume(0.25);
    final incoming = await preferences.exportSnapshot();
    await preferences.setVolume(0.8);
    store.writes.clear();
    archive = _archive(incoming);
    directory = await Directory.systemTemp.createTemp(
      'tuneberth-maintenance-service-',
    );
    path = p.join(directory.path, 'library.db');
    database = await MusicDatabase.open(customPath: path);
    other = await MusicDatabase.open(customPath: path);
    nonce = 0;
  });

  tearDown(() async {
    await other.close();
    await database.close();
    await directory.delete(recursive: true);
  });

  Future<BackupRestoreMaintenanceLease> acquire() =>
      database.acquireBackupRestoreMaintenance(
        bootId: 'service-test-boot',
        connectionId: 'host-connection',
        nonce: 'attempt-${++nonce}',
      );

  BackupRestoreService service([BackupRestoreMaintenanceLease? lease]) =>
      BackupRestoreService(
        database: database,
        preferences: preferences,
        maintenanceLease: lease,
      );

  Future<void> expectFenced() async {
    await expectLater(other.createPlaylist('必须被阻止'), throwsA(anything));
  }

  test('external lease retains fence after apply until host release', () async {
    final lease = await acquire();
    final restore = service(lease);
    final receipt = await restore.apply(await restore.preview(archive));
    expect(receipt.preferencesPending, isFalse);
    expect(preferences.volume, 0.25);
    final state = await other.getBackupRestoreMaintenance();
    expect(state.activeLease, lease);
    expect(state.pendingDigest, isNull);
    expect(state.blocked, isTrue);
    await expectFenced();
    await other.releaseBackupRestoreMaintenance(lease);
    await other.createPlaylist('新运行图已就绪');
    expect((await database.getBackupSnapshot()).playlists, hasLength(2));
  });

  test(
    'revoked external capability cannot merge or write preferences',
    () async {
      final lease = await acquire();
      final restore = service(lease);
      final preview = await restore.preview(archive);
      await other.releaseBackupRestoreMaintenance(lease);
      final newer = await acquire();
      await expectLater(
        restore.apply(preview),
        throwsA(isA<BackupRestoreException>()),
      );
      expect((await database.getBackupSnapshot()).tracks, isEmpty);
      expect(
        await database.getBackupRestoreReceipt(preview.archiveDigest),
        isNull,
      );
      expect(store.writes, isEmpty);
      expect(preferences.volume, 0.8);
      expect((await database.getBackupRestoreMaintenance()).activeLease, newer);
      await database.releaseBackupRestoreMaintenance(newer);
    },
  );

  test(
    'failed external target releases only reservation and recovers once',
    () async {
      final lease = await acquire();
      final restore = service(lease);
      final preview = await restore.preview(archive);
      store.onWrite = (key) async =>
          key.endsWith('tuneberth.playback.muted') ? false : null;
      await expectLater(
        restore.apply(preview),
        throwsA(isA<BackupRestoreException>()),
      );
      final before = await database.getBackupSnapshot();
      expect(before.tracks, hasLength(1));
      expect(before.history.single.playCount, 5);
      expect((await database.getBackupRestoreMaintenance()).activeLease, lease);
      await database.releaseBackupRestoreMaintenance(lease);
      final released = await other.getBackupRestoreMaintenance();
      expect(released.activeLease, isNull);
      expect(released.pendingDigest, preview.archiveDigest);
      await expectFenced();
      await expectLater(
        database.completeBackupRestore(
          preview.archiveDigest,
          maintenanceLease: lease,
        ),
        throwsA(isA<BackupRestoreException>()),
      );
      final fresh = await acquire();
      store.onWrite = null;
      final recovery = service(fresh);
      final receipt = await recovery.recoverPending();
      expect(receipt!.preferencesPending, isFalse);
      final after = await database.getBackupSnapshot();
      expect(after.catalogRevision, before.catalogRevision);
      expect(after.playlists, hasLength(1));
      expect(after.history.single.playCount, 5);
      expect((await database.getBackupRestoreMaintenance()).activeLease, fresh);
      await expectFenced();
      await database.releaseBackupRestoreMaintenance(fresh);
      expect(await service().recoverPending(), isNull);
      await other.createPlaylist('恢复完成');
    },
  );

  test(
    'standalone failure releases reservation but preserves pending fence',
    () async {
      final restore = service();
      store.onWrite = (_) async => false;
      await expectLater(
        restore.apply(await restore.preview(archive)),
        throwsA(isA<BackupRestoreException>()),
      );
      final state = await database.getBackupRestoreMaintenance();
      expect(state.activeLease, isNull);
      expect(state.pendingDigest, isNotNull);
      await expectFenced();
      store.onWrite = null;
      final result = await service().recoverPending();
      expect(result!.preferencesPending, isFalse);
      expect((await database.getBackupRestoreMaintenance()).blocked, isFalse);
      expect((await database.getBackupSnapshot()).tracks, hasLength(1));
      await other.createPlaylist('可写');
    },
  );

  test('standalone apply cannot steal foreign reservation', () async {
    final restore = service();
    final preview = await restore.preview(archive);
    final foreign = await acquire();
    await expectLater(
      restore.apply(preview),
      throwsA(isA<BackupRestoreException>()),
    );
    expect((await database.getBackupRestoreMaintenance()).activeLease, foreign);
    expect((await database.getBackupSnapshot()).tracks, isEmpty);
    expect(store.writes, isEmpty);
    await database.releaseBackupRestoreMaintenance(foreign);
  });

  test(
    'standalone pending recovery cannot steal a foreign reservation',
    () async {
      final failed = service();
      store.onWrite = (_) async => false;
      await expectLater(
        failed.apply(await failed.preview(archive)),
        throwsA(isA<BackupRestoreException>()),
      );
      final foreign = await acquire();
      store.onWrite = null;
      store.writes.clear();
      await expectLater(
        service().recoverPending(),
        throwsA(isA<BackupRestoreException>()),
      );
      expect(store.writes, isEmpty);
      expect(
        (await database.getBackupRestoreMaintenance()).activeLease,
        foreign,
      );
      await database.releaseBackupRestoreMaintenance(foreign);
      await service().recoverPending();
    },
  );

  test('empty recovery never consumes a maintenance generation', () async {
    for (var i = 0; i < 5; i++) {
      expect(await service().recoverPending(), isNull);
    }
    expect(store.writes, isEmpty);
    final first = await acquire();
    expect(first.generation, 1);
    await database.releaseBackupRestoreMaintenance(first);
  });

  test(
    'reservation without pending fails closed on startup recovery',
    () async {
      final foreign = await acquire();
      await expectLater(
        service().recoverPending(),
        throwsA(isA<BackupRestoreException>()),
      );
      expect(
        (await database.getBackupRestoreMaintenance()).activeLease,
        foreign,
      );
      expect(await database.getPendingBackupRestore(), isNull);
      expect(store.writes, isEmpty);
      await database.releaseBackupRestoreMaintenance(foreign);
    },
  );

  test(
    'preference application completes before cross-connection revocation',
    () async {
      final lease = await acquire();
      final restore = service(lease);
      final preview = await restore.preview(archive);
      final reached = Completer<void>();
      final unblock = Completer<void>();
      store.onWrite = (key) async {
        if (key.endsWith('tuneberth.theme_mode')) {
          if (!reached.isCompleted) reached.complete();
          await unblock.future;
        }
        return null;
      };
      final applied = restore.apply(preview);
      await reached.future.timeout(const Duration(seconds: 5));
      var revoked = false;
      final revocation = other.releaseBackupRestoreMaintenance(lease).then((
        state,
      ) {
        revoked = true;
        return state;
      });
      try {
        await Future<void>.delayed(const Duration(milliseconds: 30));
        expect(revoked, isFalse);
      } finally {
        unblock.complete();
      }
      expect((await applied).preferencesPending, isFalse);
      expect((await revocation).blocked, isFalse);
      final writes = List<String>.of(store.writes);
      await preferences.setVolume(0.9);
      await Future<void>.delayed(Duration.zero);
      expect(preferences.volume, 0.9);
      expect(store.writes, hasLength(writes.length + 1));
      await other.createPlaylist('撤销已确认');
    },
  );
}
