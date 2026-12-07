import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
// Observe actual preference acknowledgements and journal recovery.
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:tuneberth/app/app_graph_environment.dart';
import 'package:tuneberth/app/app_process_services.dart';
import 'package:tuneberth/app/app_restore_attempt.dart';
import 'package:tuneberth/core/backup/backup_archive.dart';
import 'package:tuneberth/core/backup/backup_restore_identity.dart';
import 'package:tuneberth/core/backup/backup_restore_service.dart';
import 'package:tuneberth/core/network/cloud115_gateway.dart';
import 'package:tuneberth/core/storage/app_preferences.dart';
import 'package:tuneberth/core/storage/music_database.dart';
import 'package:tuneberth/core/storage/music_database_snapshot.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/playback/domain/playback_engine.dart';
import 'package:tuneberth/features/playback/domain/playback_session_snapshot.dart';
import 'package:tuneberth/features/playback/domain/playback_source.dart';
import 'package:tuneberth/features/playback/domain/system_media_session.dart';

const _existing = MusicTrack(
  id: 'local:destination',
  sourceId: 'destination',
  sourceType: MusicSourceType.local,
  title: 'Destination song',
  filePath: '/never-open/destination.flac',
  extension: 'flac',
);
const _incoming = MusicTrack(
  id: 'local:incoming',
  sourceId: 'incoming',
  sourceType: MusicSourceType.local,
  title: 'Incoming song',
  filePath: '/never-trust/incoming.flac',
  extension: 'flac',
);

final class _Store extends InMemorySharedPreferencesStore {
  _Store() : super.empty();
  bool failWrites = false;

  @override
  Future<bool> setValue(String valueType, String key, Object value) =>
      failWrites ? Future.value(false) : super.setValue(valueType, key, value);

  @override
  Future<bool> remove(String key) =>
      failWrites ? Future.value(false) : super.remove(key);
}

final class _Gateway implements Cloud115Gateway {
  @override
  int get sessionEpoch => 0;
  @override
  void registerKnownTrack(MusicTrack track) {}
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Unexpected cloud work ${invocation.memberName}');
}

final class _Engine implements PlaybackEngine {
  final events = StreamController<PlaybackState>.broadcast(sync: true);
  bool failVolume = false;
  bool failDispose = false;
  int disposals = 0;
  @override
  Stream<PlaybackState> get states => events.stream;
  @override
  Future<void> setVolume(double volume) async {
    if (failVolume) throw StateError('Unconfirmed native settings');
  }

  @override
  Future<void> setMuted(bool muted) async {}
  @override
  Future<List<AudioOutputDeviceInfo>> listAudioDevices() async => const [];
  @override
  Future<void> setAudioDevice(String deviceId) async {}
  @override
  Future<void> load(
    PlaybackSource source, {
    Duration position = Duration.zero,
  }) => Future.error(StateError('Unexpected media load'));
  @override
  Future<void> play() => Future.error(StateError('Unexpected autoplay'));
  @override
  Future<void> pause() => Future.error(StateError('Unexpected pause'));
  @override
  Future<void> stop() => Future.error(StateError('Unexpected stop'));
  @override
  Future<void> seek(Duration position) =>
      Future.error(StateError('Unexpected seek'));
  @override
  Future<void> dispose() async {
    if (failDispose) throw StateError('Unconfirmed native disposal');
    disposals++;
    if (disposals == 1) await events.close();
  }
}

final class _Media implements SystemMediaSession {
  bool failQueue = false;
  bool failClear = false;
  int disposals = 0;
  Completer<void>? queueGate;
  final entered = Completer<void>();
  int queues = 0;
  @override
  void bindControls(SystemMediaControls controls) {}
  @override
  Future<void> updateMetadata(MusicTrack? track) async {
    if (track == null && failClear) throw StateError('Unconfirmed media clear');
  }

  @override
  Future<void> updateQueueMetadata(
    List<MusicTrack> tracks,
    int currentIndex,
  ) async {
    if (tracks.isEmpty) return;
    queues++;
    if (!entered.isCompleted) entered.complete();
    await queueGate?.future;
    if (failQueue) throw StateError('Lost media ACK');
  }

  @override
  Future<void> updatePlaybackState(
    PlaybackState state, {
    bool canGoNext = false,
    bool canGoPrevious = false,
  }) async {}
  @override
  Future<void> dispose() async => disposals++;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late SharedPreferencesStorePlatform previousStore;
  late _Store store;
  late AppPreferences preferences;
  late Directory directory;
  late String databasePath;
  late MusicDatabase observer;
  late AppProcessServices process;
  late BackupArchive archive;
  late _Media media;
  late List<_Engine> engines;
  late List<MusicDatabase> connections;
  late AppRestoreAttempt attempt;
  Completer<void>? loadGate;
  var nextEngineFails = false;

  setUp(() async {
    previousStore = SharedPreferencesStorePlatform.instance;
    SharedPreferences.setMockInitialValues({});
    store = _Store();
    SharedPreferencesStorePlatform.instance = store;
    preferences = await AppPreferences.load();
    await preferences.setVolume(0.25);
    await preferences.setPlaybackSession(
      PlaybackSessionSnapshot(
        queueIds: [_incoming.id, _incoming.id],
        currentIndex: 1,
        position: const Duration(microseconds: 1234567),
      ),
    );
    archive = BackupArchive(
      sourceLibraryId: '0123456789abcdef0123456789abcdef',
      createdAtMillis: 1,
      database: MusicDatabaseBackupSnapshot(
        catalogRevision: 1,
        localRevision: 0,
        tracks: const [BackupTrackRecord(track: _incoming, updatedAtMillis: 1)],
        favorites: const [
          BackupFavoriteRecord(trackId: 'local:incoming', createdAtMillis: 1),
        ],
        playlists: const [],
        playlistItems: const [],
        history: const [
          BackupHistoryRecord(
            trackId: 'local:incoming',
            lastPositionMs: 10,
            playCount: 3,
            lastPlayedAtMillis: 1,
          ),
        ],
        localRoots: const [],
        reservedIdentityIds: const {},
      ),
      preferences: await preferences.exportSnapshot(),
    );
    await preferences.setVolume(0.8);
    await preferences.setPlaybackSession(
      PlaybackSessionSnapshot(
        queueIds: [_existing.id],
        currentIndex: 0,
        position: const Duration(microseconds: 7654321),
      ),
    );
    directory = await Directory.systemTemp.createTemp(
      'tuneberth-restore-attempt-',
    );
    databasePath = p.join(directory.path, 'library.db');
    observer = await MusicDatabase.open(customPath: databasePath);
    await observer.upsertTracks([_existing]);
    media = _Media();
    process = AppProcessServices(createMediaSession: () async => media);
    engines = [];
    connections = [];
    loadGate = null;
    nextEngineFails = false;
    attempt = AppRestoreAttempt(
      process: process,
      archive: archive,
      environment: AppGraphEnvironment(
        loadPreferences: () async {
          await loadGate?.future;
          return preferences;
        },
        openDatabase: () async {
          final connection = await MusicDatabase.open(customPath: databasePath);
          connections.add(connection);
          return connection;
        },
        supportDirectory: () async =>
            Directory(p.join(directory.path, 'support')),
        decorateGateway: (_) => _Gateway(),
        createAudio: (_) async {
          final engine = _Engine()
            ..failVolume = nextEngineFails
            ..failDispose = nextEngineFails;
          engines.add(engine);
          return AppGraphAudio(engine: engine);
        },
      ),
    );
  });

  tearDown(() async {
    store.failWrites = false;
    media.failQueue = false;
    media.failClear = false;
    final queueGate = media.queueGate;
    if (queueGate != null && !queueGate.isCompleted) queueGate.complete();
    final gate = loadGate;
    if (gate != null && !gate.isCompleted) gate.complete();
    for (final engine in engines) {
      engine.failDispose = false;
    }
    await attempt.close();
    await process.close();
    for (final connection in connections) {
      await connection.close();
    }
    await observer.close();
    await directory.delete(recursive: true);
    SharedPreferencesStorePlatform.instance = previousStore;
  });

  test('final preparation fences writers and confirmation restores once into a paused graph', () async {
    final first = attempt.prepare();
    expect(identical(attempt.prepare(), first), isTrue);
    final preview = await first;
    expect(attempt.phase, AppRestoreAttemptPhase.awaitingConfirmation);
    expect(attempt.canCancel, isTrue);
    expect(preview.trackCount, 1);
    expect((await observer.getBackupRestoreMaintenance()).blocked, isTrue);
    expect((await observer.getBackupSnapshot()).tracks, hasLength(1));
    expect(engines, isEmpty);
    await expectLater(
      observer.createPlaylist('Fenced writer'),
      throwsA(anything),
    );
    final confirming = attempt.confirm();
    expect(identical(attempt.confirm(), confirming), isTrue);
    final graph = await confirming;
    expect(attempt.phase, AppRestoreAttemptPhase.ready);
    expect(attempt.canCancel, isFalse);
    expect(attempt.hasApplied, isTrue);
    expect(graph.playbackCoordinator.status, PlaybackStatus.paused);
    final restoredId = backupRestoredTrackId(
      archive.sourceLibraryId,
      _incoming.id,
    );
    expect(graph.playbackCoordinator.queue.map((track) => track.id), [
      restoredId,
      restoredId,
    ]);
    expect(graph.playbackCoordinator.queueIndex, 1);
    expect(graph.playbackCoordinator.position.inMicroseconds, 1234567);
    expect((await observer.getBackupRestoreMaintenance()).blocked, isFalse);
    expect((await observer.getBackupSnapshot()).history.single.playCount, 3);
    expect(identical(await attempt.confirm(), graph), isTrue);
    expect(engines, hasLength(1));
    await expectLater(
      connections.first.getCatalogRevision(),
      throwsA(anything),
    );
  });

  test(
    'cancellation rebuilds current durable data without importing archive',
    () async {
      final preview = await attempt.prepare();
      final graph = await attempt.cancel();
      expect(attempt.isCancellation, isTrue);
      expect(attempt.hasApplied, isFalse);
      expect(graph.playbackCoordinator.queue.single.id, _existing.id);
      expect(graph.playbackCoordinator.position.inMicroseconds, 7654321);
      expect(preferences.volume, 0.8);
      expect(
        await observer.getBackupRestoreReceipt(preview.archiveDigest),
        isNull,
      );
      expect((await observer.getBackupSnapshot()).tracks, hasLength(1));
      await expectLater(attempt.confirm(), throwsStateError);
      expect(identical(await attempt.cancel(), graph), isTrue);
    },
  );

  test('uncertain preference application retries the same receipt without repeating merge', () async {
    final preview = await attempt.prepare();
    store.failWrites = true;
    await expectLater(
      attempt.confirm(),
      throwsA(isA<BackupRestoreException>()),
    );
    expect(attempt.canCancel, isFalse);
    await expectLater(attempt.cancel(), throwsStateError);
    final pending = await observer.getBackupRestoreReceipt(
      preview.archiveDigest,
    );
    expect(pending!.preferencesPending, isTrue);
    expect(engines, isEmpty);
    store.failWrites = false;
    await attempt.confirm();
    expect((await observer.getBackupSnapshot()).history.single.playCount, 3);
    expect((await observer.getBackupSnapshot()).tracks, hasLength(2));
    expect(attempt.receipt!.preferencesPending, isFalse);
    expect(preferences.volume, 0.25);
  });

  test(
    'media publication retry retains the same candidate after release',
    () async {
      await attempt.prepare();
      media.failQueue = true;
      await expectLater(attempt.confirm(), throwsStateError);
      final candidate = attempt.candidate;
      expect(candidate, isNotNull);
      expect((await observer.getBackupRestoreMaintenance()).blocked, isFalse);
      expect(engines, hasLength(1));
      media.failQueue = false;
      await attempt.confirm();
      expect(identical(attempt.candidate, candidate), isTrue);
      expect(engines, hasLength(1));
      expect(media.queues, 2);
      expect((await observer.getBackupSnapshot()).history.single.playCount, 3);
    },
  );

  test(
    'close recovers a committed pending journal before exact release',
    () async {
      final preview = await attempt.prepare();
      store.failWrites = true;
      await expectLater(
        attempt.confirm(),
        throwsA(isA<BackupRestoreException>()),
      );
      await expectLater(
        attempt.close(),
        throwsA(isA<BackupRestoreException>()),
      );
      expect((await observer.getBackupRestoreMaintenance()).blocked, isTrue);
      store.failWrites = false;
      await attempt.close();
      expect(attempt.phase, AppRestoreAttemptPhase.closed);
      expect((await observer.getBackupRestoreMaintenance()).blocked, isFalse);
      expect(
        (await observer.getBackupRestoreReceipt(preview.archiveDigest))!
            .preferencesPending,
        isFalse,
      );
      expect(engines, isEmpty);
    },
  );

  test('optional media clear failure permits process cleanup after graph resources release', () async {
    await attempt.prepare();
    final graph = await attempt.confirm();
    media.failClear = true;
    await attempt.close();
    expect(attempt.phase, AppRestoreAttemptPhase.closed);
    expect(graph.hasReleasedGraphResources, isTrue);
    expect(engines.single.disposals, 1);
    await expectLater(process.close(), throwsStateError);
    expect(media.disposals, 1);
    await process.close();
    expect(media.disposals, 1);
  });

  test('failed activation and media clear still release candidate residence for final process cleanup', () async {
    await attempt.prepare();
    media.failQueue = true;
    await expectLater(attempt.confirm(), throwsStateError);
    final candidate = attempt.candidate!;
    expect(candidate.phase.name, 'activating');
    media.failClear = true;
    await attempt.close();
    expect(attempt.phase, AppRestoreAttemptPhase.closed);
    expect(candidate.phase.name, 'retired');
    expect(engines.single.disposals, 1);
    expect((await observer.getBackupRestoreMaintenance()).blocked, isFalse);
    await expectLater(process.close(), throwsStateError);
    expect(media.disposals, 1);
    await process.close();
    expect(media.disposals, 1);
    expect(engines.single.disposals, 1);
  });

  test(
    'changed portable destination requires a fresh explicit confirmation',
    () async {
      await attempt.prepare();
      await preferences.setVolume(0.6);
      await expectLater(
        attempt.confirm(),
        throwsA(
          isA<BackupRestoreException>().having(
            (error) => error.stale,
            'stale',
            isTrue,
          ),
        ),
      );
      expect(attempt.phase, AppRestoreAttemptPhase.awaitingConfirmation);
      expect(attempt.canCancel, isTrue);
      expect(attempt.hasApplied, isFalse);
      expect((await observer.getBackupSnapshot()).tracks, hasLength(1));
      await attempt.confirm();
      expect(attempt.phase, AppRestoreAttemptPhase.ready);
      expect(preferences.volume, 0.25);
    },
  );

  test('failed construction must confirm exact rollback before another graph is built', () async {
    await attempt.prepare();
    nextEngineFails = true;
    await expectLater(attempt.confirm(), throwsStateError);
    expect(engines, hasLength(1));
    await expectLater(attempt.confirm(), throwsStateError);
    expect(engines, hasLength(1));
    engines.single.failDispose = false;
    nextEngineFails = false;
    await attempt.confirm();
    expect(engines, hasLength(2));
    expect((await observer.getBackupSnapshot()).history.single.playCount, 3);
  });

  test(
    'close waits accepted preparation without acquiring a late lease',
    () async {
      loadGate = Completer<void>();
      final preparing = attempt.prepare();
      final result = expectLater(preparing, throwsStateError);
      final closing = attempt.close();
      var closed = false;
      unawaited(closing.then((_) => closed = true));
      await Future<void>.delayed(Duration.zero);
      expect(closed, isFalse);
      loadGate!.complete();
      await result;
      await closing;
      expect(connections, isEmpty);
      expect((await observer.getBackupRestoreMaintenance()).blocked, isFalse);
    },
  );
}
