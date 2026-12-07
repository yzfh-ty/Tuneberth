import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
// Test the real optimistic platform cache with durable ACK failures.
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:tuneberth/core/backup/backup_archive.dart';
import 'package:tuneberth/core/backup/backup_export_service.dart';
import 'package:tuneberth/core/backup/backup_restore_identity.dart';
import 'package:tuneberth/core/backup/backup_restore_service.dart';
import 'package:tuneberth/core/storage/app_preferences.dart';
import 'package:tuneberth/core/storage/app_preferences_snapshot.dart';
import 'package:tuneberth/core/storage/music_database.dart';
import 'package:tuneberth/core/storage/music_database_restore.dart';
import 'package:tuneberth/core/storage/music_database_snapshot.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/playback/domain/crossfade_control.dart';
import 'package:tuneberth/features/playback/domain/equalizer_settings.dart';
import 'package:tuneberth/features/playback/domain/playback_session_snapshot.dart';
import 'package:tuneberth/features/playback/domain/replay_gain_settings.dart';

const _origin = '0123456789abcdef0123456789abcdef';

final class _RestoreStore extends InMemorySharedPreferencesStore {
  _RestoreStore() : super.empty();

  Future<bool?> Function(String key, Object? value)? onWrite;
  final writes = <String>[];

  Future<bool> _write(
    String key,
    Object? value,
    Future<bool> Function() persist,
  ) async {
    writes.add(key);
    return await onWrite?.call(key, value) ?? await persist();
  }

  @override
  Future<bool> setValue(String valueType, String key, Object value) =>
      _write(key, value, () => super.setValue(valueType, key, value));

  @override
  Future<bool> remove(String key) => _write(key, null, () => super.remove(key));
}

AppPreferencesSnapshot _settings({
  Map<String, int> offsets = const {'115:same': 350, 'deleted:old': -250},
  PlaybackSessionSnapshot? session,
  bool includeSession = true,
}) => AppPreferencesSnapshot(
  themeMode: ThemeMode.dark,
  volume: 0.35,
  muted: true,
  playbackMode: 'shuffle',
  playbackRate: 1.25,
  equalizer: EqualizerSettings(enabled: true).withBand(3, -4),
  replayGain: ReplayGainSettings(mode: ReplayGainMode.album, preampDb: 2),
  crossfade: const CrossfadeSettings(enabled: true),
  lyricOffsetsMs: offsets,
  playbackSession: !includeSession
      ? null
      : session ??
            PlaybackSessionSnapshot(
              queueIds: ['115:same', 'local:old', '115:same', 'deleted:old'],
              currentIndex: 2,
              position: const Duration(microseconds: 12000123),
              nextUpIds: ['local:old', 'deleted:old'],
              shuffle: PlaybackShuffleSnapshot(
                historyIds: ['local:old', '115:same', '115:same'],
                cursor: 2,
                remainingIds: ['deleted:old', 'local:old'],
              ),
            ),
);

BackupArchive _archive({
  AppPreferencesSnapshot? settings,
  int createdAtMillis = 123456,
}) => BackupArchive(
  sourceLibraryId: _origin,
  createdAtMillis: createdAtMillis,
  database: MusicDatabaseBackupSnapshot(
    catalogRevision: 999,
    localRevision: 888,
    tracks: const [
      BackupTrackRecord(
        track: MusicTrack(
          id: '115:same',
          sourceId: 'same',
          sourceType: MusicSourceType.cloud115,
          title: '其他账号的同 ID 曲目',
          duration: Duration(microseconds: 3456789),
          fileName: 'same.flac',
          sha1: 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
          pickCode: 'expired-pick-code',
          lyrics: '[00:01.00]保留歌词',
          coverPath: '/old-device/cover.jpg',
          artwork: null,
        ),
        updatedAtMillis: -100,
      ),
      BackupTrackRecord(
        track: MusicTrack(
          id: 'local:old',
          sourceId: '/old-device/song.flac',
          sourceType: MusicSourceType.local,
          title: '旧设备本地歌曲',
          filePath: '/old-device/song.flac',
          fileName: 'song.flac',
          localIdentityPinned: true,
        ),
        updatedAtMillis: 200,
      ),
    ],
    favorites: const [
      BackupFavoriteRecord(trackId: '115:same', createdAtMillis: -50),
      BackupFavoriteRecord(trackId: 'local:old', createdAtMillis: 50),
    ],
    playlists: const [
      BackupPlaylistRecord(
        id: 3,
        name: '同名歌单',
        createdAtMillis: -300,
        updatedAtMillis: 100,
      ),
      BackupPlaylistRecord(
        id: 9,
        name: '空歌单',
        createdAtMillis: 100,
        updatedAtMillis: 200,
      ),
    ],
    playlistItems: const [
      BackupPlaylistItemRecord(
        playlistId: 3,
        trackId: 'local:old',
        position: -5,
      ),
      BackupPlaylistItemRecord(
        playlistId: 3,
        trackId: '115:same',
        position: 50,
      ),
    ],
    history: const [
      BackupHistoryRecord(
        trackId: '115:same',
        lastPositionMs: 3000,
        playCount: 7,
        lastPlayedAtMillis: 500,
      ),
      BackupHistoryRecord(
        trackId: 'local:old',
        lastPositionMs: -1,
        playCount: -10,
        lastPlayedAtMillis: -100,
      ),
    ],
    localRoots: const ['/old-device'],
    reservedIdentityIds: const {'local:old', 'local:deleted'},
  ),
  preferences: settings ?? _settings(),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory directory;
  late String databasePath;
  late MusicDatabase database;
  late _RestoreStore store;
  late AppPreferences preferences;
  late BackupRestoreService service;
  final extraConnections = <MusicDatabase>[];

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    store = _RestoreStore();
    SharedPreferencesStorePlatform.instance = store;
    preferences = await AppPreferences.load();
    directory = await Directory.systemTemp.createTemp('tuneberth-restore-');
    databasePath = p.join(directory.path, 'library.db');
    database = await MusicDatabase.open(customPath: databasePath);
    service = BackupRestoreService(
      database: database,
      preferences: preferences,
    );
  });

  tearDown(() async {
    for (final connection in extraConnections.reversed) {
      await connection.close();
    }
    extraConnections.clear();
    await database.close();
    await directory.delete(recursive: true);
  });

  test('preview is read-only and counts every logical collection', () async {
    final before = await database.getBackupSnapshot();
    final plan = await service.preview(_archive());
    expect(plan.trackCount, 2);
    expect(plan.playlistCount, 2);
    expect(plan.favoriteCount, 2);
    expect(plan.historyCount, 2);
    expect(plan.sessionEntryCount, 4);
    expect(plan.createdAtMillis, 123456);
    expect(plan.alreadyApplied, isFalse);
    expect(plan.archiveDigest, matches(RegExp(r'^[0-9a-f]{64}$')));
    final after = await database.getBackupSnapshot();
    expect(after.catalogRevision, before.catalogRevision);
    expect(after.localRevision, before.localRevision);
    expect(after.tracks, isEmpty);
    expect(store.writes, isEmpty);
    expect(await database.getPendingBackupRestore(), isNull);
  });

  test(
    'merge keeps conflicting playable IDs and remaps all associations',
    () async {
      await database.upsertTracks(const [
        MusicTrack(
          id: '115:same',
          sourceId: 'same',
          sourceType: MusicSourceType.cloud115,
          title: '当前账号曲目',
        ),
      ]);
      await database.setFavorite('115:same', true);
      await database.createPlaylist('同名歌单');
      await database.setLocalSources(['/current-device']);
      await preferences.setLocalFolders(['/current-device']);
      await preferences.setOpen115AppId('12345');
      await preferences.setAudioOutputDevice('original-output');
      await preferences.setLyricOffset(
        '115:same',
        const Duration(milliseconds: 9),
      );
      final origin = await database.getBackupLibraryId();
      final receipt = await service.apply(await service.preview(_archive()));
      expect(receipt.preferencesPending, isFalse);
      expect(receipt.addedTracks, 2);
      expect(receipt.addedPlaylists, 2);
      expect(await database.getBackupLibraryId(), origin);
      expect((await database.getTrackById('115:same'))!.title, '当前账号曲目');
      final cloudId = backupRestoredTrackId(_origin, '115:same');
      final localId = backupRestoredTrackId(_origin, 'local:old');
      final deletedId = backupRestoredTrackId(_origin, 'deleted:old');
      final imported = await database.getTrackById(cloudId);
      expect(imported!.needsRelink, isTrue);
      expect(imported.sourceType, MusicSourceType.unresolved);
      expect(imported.restoredFrom!.libraryId, _origin);
      expect(imported.restoredFrom!.trackId, '115:same');
      expect(imported.restoredFrom!.sourceType, MusicSourceType.cloud115);
      expect(imported.duration, const Duration(microseconds: 3456789));
      final local = (await database.getTrackById(localId))!;
      expect(local.localIdentityPinned, isFalse);
      expect(local.restoredFrom!.wasLocalIdentityPinned, isTrue);
      final snapshot = await database.getBackupSnapshot();
      expect(snapshot.localRoots, ['/current-device']);
      expect(snapshot.favorites.map((row) => row.trackId).toSet(), {
        '115:same',
        cloudId,
        localId,
      });
      expect(snapshot.playlists, hasLength(3));
      final restoredPlaylist = snapshot.playlists.singleWhere(
        (row) => row.createdAtMillis == -300,
      );
      expect(restoredPlaylist.updatedAtMillis, 100);
      final items = snapshot.playlistItems.where(
        (row) => row.playlistId == restoredPlaylist.id,
      );
      expect(items.map((row) => (row.trackId, row.position)), [
        (localId, -5),
        (cloudId, 50),
      ]);
      expect(snapshot.history, hasLength(2));
      expect(
        snapshot.history.singleWhere((row) => row.trackId == cloudId).playCount,
        7,
      );
      expect(
        snapshot.history.singleWhere((row) => row.trackId == localId).playCount,
        -10,
      );
      final settings = await preferences.exportSnapshot();
      expect(settings.volume, 0.35);
      expect(settings.lyricOffsetsMs, {
        '115:same': 9,
        cloudId: 350,
        deletedId: -250,
      });
      final session = settings.playbackSession!;
      expect(session.queueIds, [cloudId, localId, cloudId, deletedId]);
      expect(session.currentIndex, 2);
      expect(session.position, const Duration(microseconds: 12000123));
      expect(session.nextUpIds, [localId, deletedId]);
      expect(session.shuffle!.historyIds, [localId, cloudId, cloudId]);
      expect(session.shuffle!.remainingIds, [deletedId, localId]);
      expect(preferences.localFolders, ['/current-device']);
      expect(preferences.open115AppId, '12345');
      expect(preferences.audioOutputDevice, 'original-output');
      expect(await database.getPendingBackupRestore(), isNull);
    },
  );

  test(
    'same-origin aliases preserve occurrences and normalize successor IDs',
    () async {
      final source = _archive();
      final raw = source.database.tracks.first.track;
      final canonicalId = backupRestoredTrackId(_origin, raw.id);
      final alias = raw.copyWith(
        id: canonicalId,
        sourceType: MusicSourceType.unresolved,
        restoredFrom: RestoredTrackOrigin(
          libraryId: _origin,
          trackId: raw.id,
          sourceType: raw.sourceType,
        ),
      );
      final archive = BackupArchive(
        sourceLibraryId: _origin,
        createdAtMillis: source.createdAtMillis,
        database: MusicDatabaseBackupSnapshot(
          catalogRevision: 0,
          localRevision: 0,
          tracks: [
            source.database.tracks.first,
            BackupTrackRecord(track: alias, updatedAtMillis: 100),
            source.database.tracks.last,
          ],
          favorites: const [],
          playlists: const [],
          playlistItems: const [],
          history: const [],
          localRoots: null,
          reservedIdentityIds: const {},
        ),
        preferences: _settings(
          offsets: const {},
          session: PlaybackSessionSnapshot(
            queueIds: [raw.id, 'local:old', canonicalId, raw.id],
            currentIndex: 2,
            position: const Duration(microseconds: 1234567),
            nextUpIds: [raw.id, 'local:old', canonicalId],
            shuffle: PlaybackShuffleSnapshot(
              historyIds: [raw.id, 'local:old', canonicalId, raw.id],
              cursor: 2,
              remainingIds: [raw.id, 'local:old'],
            ),
          ),
        ),
      );
      final receipt = await service.apply(await service.preview(archive));
      expect(receipt.preferencesPending, isFalse);
      expect(receipt.addedTracks, 2);
      final localId = backupRestoredTrackId(_origin, 'local:old');
      final session = (await preferences.exportSnapshot()).playbackSession!;
      expect(session.queueIds, [
        canonicalId,
        localId,
        canonicalId,
        canonicalId,
      ]);
      expect(session.currentIndex, 2);
      expect(session.position, const Duration(microseconds: 1234567));
      expect(session.nextUpIds, [localId]);
      expect(session.shuffle!.historyIds, [
        canonicalId,
        localId,
        canonicalId,
        canonicalId,
      ]);
      expect(session.shuffle!.cursor, 2);
      expect(session.shuffle!.remainingIds, [localId]);
      expect(PlaybackSessionSnapshot.tryDecode(session.encode()), isNotNull);
      expect(await database.getPendingBackupRestore(), isNull);
    },
  );

  test(
    'source rescans cannot delete imported unresolved associations',
    () async {
      await service.apply(await service.preview(_archive()));
      await database.syncTracksForSource(MusicSourceType.cloud115, const []);
      await database.syncTracksForSource(MusicSourceType.local, const []);
      await database.syncTracksForSource(MusicSourceType.offline, const []);
      final snapshot = await database.getBackupSnapshot();
      expect(snapshot.tracks, hasLength(2));
      expect(snapshot.favorites, hasLength(2));
      expect(snapshot.playlistItems, hasLength(2));
      expect(snapshot.history, hasLength(2));
      expect(snapshot.tracks.every((row) => row.track.needsRelink), isTrue);
    },
  );

  test(
    'completed import never repeats merge or overwrites newer settings',
    () async {
      final archive = _archive();
      final first = await service.apply(await service.preview(archive));
      await preferences.setVolume(0.9);
      await preferences.setPlaybackSession(null);
      final before = await database.getBackupSnapshot();
      store.writes.clear();
      final plan = await service.preview(archive);
      expect(plan.alreadyApplied, isTrue);
      final again = await service.apply(plan);
      final after = await database.getBackupSnapshot();
      expect(again.archiveDigest, first.archiveDigest);
      expect(after.catalogRevision, before.catalogRevision);
      expect(after.playlists, hasLength(2));
      expect(
        after.history.map((row) => row.playCount),
        before.history.map((row) => row.playCount),
      );
      expect(preferences.volume, 0.9);
      expect(preferences.playbackSession, isNull);
      expect(store.writes, isEmpty);
    },
  );

  test(
    'partial settings failure survives reopen and fences other writers',
    () async {
      var failed = false;
      store.onWrite = (key, _) async {
        if (!failed && key.endsWith('tuneberth.playback.muted')) {
          failed = true;
          return false;
        }
        return null;
      };
      final plan = await service.preview(_archive());
      await expectLater(
        service.apply(plan),
        throwsA(isA<BackupRestoreException>()),
      );
      expect(preferences.volume, 0.35);
      expect(preferences.muted, isFalse);
      final pending = (await database.getPendingBackupRestore())!;
      expect(pending.receipt.preferencesPending, isTrue);
      await expectLater(
        BackupExportService(
          database: database,
          preferences: preferences,
        ).capture(),
        throwsA(isA<BackupRestoreException>()),
      );
      final other = await MusicDatabase.open(customPath: databasePath);
      extraConnections.add(other);
      await expectLater(other.createPlaylist('应被阻止'), throwsA(anything));
      expect((await other.getBackupSnapshot()).playlists, hasLength(2));
      await database.close();
      database = await MusicDatabase.open(customPath: databasePath);
      preferences = await AppPreferences.load();
      service = BackupRestoreService(
        database: database,
        preferences: preferences,
      );
      store.onWrite = null;
      final receipt = await service.recoverPending();
      expect(receipt!.preferencesPending, isFalse);
      expect(receipt.archiveDigest, plan.archiveDigest);
      expect(preferences.muted, isTrue);
      expect(preferences.playbackSession!.position.inMicroseconds, 12000123);
      expect(await service.recoverPending(), isNull);
      expect((await database.getBackupSnapshot()).playlists, hasLength(2));
      await other.createPlaylist('恢复后可写');
      expect((await database.getBackupSnapshot()).playlists, hasLength(3));
    },
  );

  for (final kind in ['catalog', 'local', 'preferences']) {
    test(
      '$kind change after preview refuses a stale plan without merge',
      () async {
        final plan = await service.preview(_archive());
        switch (kind) {
          case 'catalog':
            await database.createPlaylist('较新歌单');
          case 'local':
            await database.setLocalSources(['/new-root']);
          case 'preferences':
            await preferences.setVolume(0.85);
        }
        store.writes.clear();
        await expectLater(
          service.apply(plan),
          throwsA(
            isA<BackupRestoreException>().having(
              (error) => error.stale,
              'stale',
              isTrue,
            ),
          ),
        );
        expect((await database.getBackupSnapshot()).tracks, isEmpty);
        expect(await database.getPendingBackupRestore(), isNull);
        expect(store.writes, isEmpty);
        await expectLater(
          service.apply(plan),
          throwsA(isA<BackupRestoreException>()),
        );
      },
    );
  }

  test(
    'pending receipt recovers its durable target without repeating merge',
    () async {
      final settings = _settings(offsets: const {}, includeSession: false);
      final archive = _archive(settings: settings);
      final plan = await service.preview(archive);
      // Model a caller losing its response after the authoritative COMMIT.
      final lease = await database.acquireBackupRestoreMaintenance(
        bootId: 'fixture-boot',
        connectionId: 'fixture-connection',
        nonce: 'lost-commit-response',
      );
      await database.commitBackupRestore(
        BackupRestoreDatabaseRequest(
          maintenanceLease: lease,
          archiveDigest: plan.archiveDigest,
          sourceLibraryId: archive.sourceLibraryId,
          incoming: archive.database,
          expectedCatalogRevision: plan.expectedCatalogRevision,
          expectedLocalRevision: plan.expectedLocalRevision,
          preferencesPayload: BackupArchiveCodec.encodePreferences(settings),
        ),
      );
      await database.releaseBackupRestoreMaintenance(lease);
      final committed = await database.getBackupSnapshot();
      await preferences.setVolume(0.8);
      final receipt = await service.apply(plan);
      final completed = await database.getBackupSnapshot();
      expect(receipt.preferencesPending, isFalse);
      expect(completed.catalogRevision, committed.catalogRevision);
      expect(completed.playlists, hasLength(2));
      expect(preferences.volume, settings.volume);
      expect(preferences.playbackSession, isNull);
    },
  );

  test(
    'other pending archive prevents a second merge until recovery',
    () async {
      store.onWrite = (_, _) async => false;
      await expectLater(
        service.apply(await service.preview(_archive())),
        throwsA(isA<BackupRestoreException>()),
      );
      final different = await service.preview(_archive(createdAtMillis: 999));
      await expectLater(
        service.apply(different),
        throwsA(isA<BackupRestoreException>()),
      );
      expect((await database.getBackupSnapshot()).playlists, hasLength(2));
      store.onWrite = null;
      await service.recoverPending();
    },
  );

  test('preview belongs to its issuing service and is single use', () async {
    final plan = await service.preview(_archive());
    final other = BackupRestoreService(
      database: database,
      preferences: preferences,
    );
    await expectLater(
      other.apply(plan),
      throwsA(isA<BackupRestoreException>()),
    );
    await service.apply(plan);
    await expectLater(
      service.apply(plan),
      throwsA(isA<BackupRestoreException>()),
    );
  });

  test(
    'lyric offset overflow is explicit and preview performs zero writes',
    () async {
      final raw = await SharedPreferences.getInstance();
      await raw.setString(
        'tuneberth.playback.lyric_offsets',
        jsonEncode({for (var i = 0; i < 2000; i++) 'existing:$i': 1}),
      );
      store.writes.clear();
      await expectLater(
        service.preview(_archive()),
        throwsA(isA<BackupRestoreException>()),
      );
      expect((await database.getBackupSnapshot()).tracks, isEmpty);
      expect(store.writes, isEmpty);
    },
  );

  test(
    'rebackup keeps original identity instead of nesting restore IDs',
    () async {
      await service.apply(await service.preview(_archive()));
      final originalSession =
          (await preferences.exportSnapshot()).playbackSession!;
      final exported = await BackupExportService(
        database: database,
        preferences: preferences,
      ).capture();
      final destination = await MusicDatabase.openInMemory();
      extraConnections.add(destination);
      final second = BackupRestoreService(
        database: destination,
        preferences: preferences,
      );
      await second.apply(await second.preview(exported));
      final tracks = (await destination.getBackupSnapshot()).tracks;
      expect(tracks.map((row) => row.track.id).toSet(), {
        backupRestoredTrackId(_origin, '115:same'),
        backupRestoredTrackId(_origin, 'local:old'),
      });
      expect(
        tracks.every((row) => row.track.restoredFrom!.libraryId == _origin),
        isTrue,
      );
      final missingId = backupRestoredTrackId(_origin, 'deleted:old');
      final references =
          (await destination.getBackupSnapshot()).trackReferences;
      expect(
        references[missingId],
        const RestoredTrackReference(
          libraryId: _origin,
          trackId: 'deleted:old',
        ),
      );
      final restored = (await preferences.exportSnapshot()).playbackSession!;
      expect(restored.encode(), originalSession.encode());
      expect(
        preferences.lyricOffsetFor(missingId),
        const Duration(milliseconds: -250),
      );
      final reexported = await BackupExportService(
        database: destination,
        preferences: preferences,
      ).capture();
      expect(
        reexported.database.trackReferences[missingId],
        references[missingId],
      );
      final codec = const BackupArchiveCodec();
      expect(
        codec
            .decode(codec.encode(reexported))
            .database
            .trackReferences[missingId],
        references[missingId],
      );
    },
  );

  test(
    'v2 completed receipt stays a no-op after the archive format upgrade',
    () async {
      const codec = BackupArchiveCodec();
      final archive = _archive();
      final legacyDigest = sha256
          .convert(codec.previousVersionBytes(archive)!)
          .toString();
      final before = await database.getBackupSnapshot();
      final lease = await database.acquireBackupRestoreMaintenance(
        bootId: 'legacy',
        connectionId: 'legacy',
        nonce: 'legacy',
      );
      await database.commitBackupRestore(
        BackupRestoreDatabaseRequest(
          archiveDigest: legacyDigest,
          sourceLibraryId: archive.sourceLibraryId,
          incoming: archive.database,
          expectedCatalogRevision: before.catalogRevision,
          expectedLocalRevision: before.localRevision,
          preferencesPayload: BackupArchiveCodec.encodePreferences(
            await preferences.exportSnapshot(),
          ),
          maintenanceLease: lease,
        ),
      );
      await database.completeBackupRestore(
        legacyDigest,
        maintenanceLease: lease,
      );
      await database.releaseBackupRestoreMaintenance(lease);
      await preferences.setVolume(0.77);
      store.writes.clear();
      final preview = await service.preview(
        codec.decode(codec.previousVersionBytes(archive)!),
      );
      expect(preview.archiveDigest, legacyDigest);
      expect(preview.alreadyApplied, isTrue);
      await service.apply(preview);
      expect((await preferences.exportSnapshot()).volume, 0.77);
      expect(store.writes, isEmpty);
      expect((await database.getBackupSnapshot()).tracks, hasLength(2));
    },
  );

  test(
    'v2 pending receipt resumes its exact preference journal after upgrade',
    () async {
      const codec = BackupArchiveCodec();
      final archive = _archive();
      final legacyDigest = sha256
          .convert(codec.previousVersionBytes(archive)!)
          .toString();
      final before = await database.getBackupSnapshot();
      final lease = await database.acquireBackupRestoreMaintenance(
        bootId: 'legacy-pending',
        connectionId: 'legacy-pending',
        nonce: 'legacy-pending',
      );
      final target = _settings(offsets: const {}, includeSession: false);
      await database.commitBackupRestore(
        BackupRestoreDatabaseRequest(
          archiveDigest: legacyDigest,
          sourceLibraryId: archive.sourceLibraryId,
          incoming: archive.database,
          expectedCatalogRevision: before.catalogRevision,
          expectedLocalRevision: before.localRevision,
          preferencesPayload: BackupArchiveCodec.encodePreferences(target),
          maintenanceLease: lease,
        ),
      );
      await database.releaseBackupRestoreMaintenance(lease);
      await preferences.setVolume(0.77);
      final preview = await service.preview(
        codec.decode(codec.previousVersionBytes(archive)!),
      );
      expect(preview.archiveDigest, legacyDigest);
      expect(preview.alreadyApplied, isFalse);
      await service.apply(preview);
      final restored = await preferences.exportSnapshot();
      expect(
        BackupArchiveCodec.encodePreferences(restored),
        BackupArchiveCodec.encodePreferences(target),
      );
      expect((await database.getBackupSnapshot()).tracks, hasLength(2));
      expect(await database.getPendingBackupRestore(), isNull);
    },
  );

  test(
    'concurrent apply is rejected while accepted preference work drains',
    () async {
      final reached = Completer<void>();
      final release = Completer<void>();
      store.onWrite = (key, _) async {
        if (key.endsWith('tuneberth.theme_mode')) {
          if (!reached.isCompleted) reached.complete();
          await release.future;
        }
        return null;
      };
      final first = await service.preview(_archive());
      final second = await service.preview(_archive(createdAtMillis: 999));
      final accepted = service.apply(first);
      try {
        await reached.future.timeout(const Duration(seconds: 5));
        await expectLater(
          service.apply(second),
          throwsA(isA<BackupRestoreException>()),
        );
      } finally {
        release.complete();
      }
      await accepted;
      expect((await database.getBackupSnapshot()).playlists, hasLength(2));
      expect(await database.getPendingBackupRestore(), isNull);
    },
  );
}
