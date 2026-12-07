import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
// Observes actual preference adapter writes and durable readback.
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:tuneberth/app/app_dependencies.dart';
import 'package:tuneberth/app/app_graph_environment.dart';
import 'package:tuneberth/app/app_process_services.dart';
import 'package:tuneberth/app/prepared_app_graph.dart';
import 'package:tuneberth/core/backup/backup_archive.dart';
import 'package:tuneberth/core/backup/backup_restore_identity.dart';
import 'package:tuneberth/core/lifecycle/runtime_graph_lifecycle.dart';
import 'package:tuneberth/core/network/cloud115_gateway.dart';
import 'package:tuneberth/core/storage/app_preferences.dart';
import 'package:tuneberth/core/storage/music_database.dart';
import 'package:tuneberth/core/storage/music_database_restore.dart';
import 'package:tuneberth/core/storage/music_database_snapshot.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/playback/domain/playback_engine.dart';
import 'package:tuneberth/features/playback/domain/equalizer_settings.dart';
import 'package:tuneberth/features/playback/domain/playback_session_snapshot.dart';
import 'package:tuneberth/features/playback/domain/playback_source.dart';
import 'package:tuneberth/features/playback/domain/system_media_session.dart';

const _local = MusicTrack(
  id: 'local:preparation',
  sourceId: 'preparation',
  sourceType: MusicSourceType.local,
  title: '本地候选',
  artist: '本地作者',
  filePath: '/must-not-open/preparation.flac',
  duration: Duration(microseconds: 9234567),
  extension: 'flac',
);
const _cloud = MusicTrack(
  id: '115:preparation',
  sourceId: 'preparation',
  sourceType: MusicSourceType.cloud115,
  title: '云端候选',
  pickCode: 'must-not-resolve',
  extension: 'flac',
);
const _origin = RestoredTrackOrigin(
  libraryId: '11111111111111111111111111111111',
  trackId: 'local:old-device',
  sourceType: MusicSourceType.local,
);
final _unresolved = MusicTrack(
  id: backupRestoredTrackId(_origin.libraryId, _origin.trackId),
  sourceId: 'old-device',
  sourceType: MusicSourceType.unresolved,
  title: '等待重新关联',
  filePath: '/must-not-trust/old-device.flac',
  extension: 'flac',
  restoredFrom: _origin,
);

final class _PreferenceStore extends InMemorySharedPreferencesStore {
  _PreferenceStore() : super.empty();

  final writes = <String>[];

  @override
  Future<bool> setValue(String valueType, String key, Object value) {
    writes.add(key);
    return super.setValue(valueType, key, value);
  }

  Future<String> durableBytes() async {
    final values = await getAll();
    final keys = values.keys.toList()..sort();
    return jsonEncode({for (final key in keys) key: values[key]});
  }
}

/// Every ordinary cloud operation, including synchronous identity registration,
/// fails at the actual downstream boundary used by the production builder.
final class _ForbiddenGateway implements Cloud115Gateway {
  final calls = <Symbol>[];

  Never _fail(Symbol method) {
    calls.add(method);
    throw StateError('Prepared graph attempted cloud work: $method');
  }

  @override
  void registerKnownTrack(MusicTrack track) => _fail(#registerKnownTrack);

  @override
  dynamic noSuchMethod(Invocation invocation) => _fail(invocation.memberName);
}

/// Native configuration is permitted; every source/timeline operation fails.
final class _Engine implements PlaybackEngine, PlaybackRateControl {
  final events = StreamController<PlaybackState>.broadcast(sync: true);
  final configuration = <String>[];
  final mediaIo = <String>[];
  final volumeEntered = Completer<void>();
  Completer<void>? volumeGate;
  bool failVolume = false;
  bool failDispose = false;
  int disposeCalls = 0;
  bool disposed = false;

  @override
  Stream<PlaybackState> get states => events.stream;

  @override
  bool get supportsPlaybackRate => true;

  @override
  double playbackRate = 1;

  Never _media(String operation) {
    mediaIo.add(operation);
    throw StateError('Prepared graph attempted media I/O: $operation');
  }

  @override
  Future<void> load(
    PlaybackSource source, {
    Duration position = Duration.zero,
  }) async => _media('load');

  @override
  Future<void> play() async => _media('play');

  @override
  Future<void> pause() async => _media('pause');

  @override
  Future<void> seek(Duration position) async => _media('seek');

  @override
  Future<void> stop() async => _media('stop');

  @override
  Future<void> setVolume(double volume) async {
    configuration.add('volume:$volume');
    if (!volumeEntered.isCompleted) volumeEntered.complete();
    await volumeGate?.future;
    if (failVolume) throw StateError('Native volume was not confirmed');
  }

  @override
  Future<void> setMuted(bool muted) async => configuration.add('muted:$muted');

  @override
  Future<List<AudioOutputDeviceInfo>> listAudioDevices() async {
    configuration.add('devices');
    return const [
      AudioOutputDeviceInfo(id: 'prepared-device', label: 'Prepared device'),
    ];
  }

  @override
  Future<void> setAudioDevice(String deviceId) async =>
      configuration.add('device:$deviceId');

  @override
  Future<void> setPlaybackRate(double rate) async {
    configuration.add('rate:$rate');
    playbackRate = rate;
  }

  @override
  Future<void> dispose() async {
    disposeCalls++;
    if (failDispose) throw StateError('Native disposal is unconfirmed');
    if (disposed) return;
    disposed = true;
    await events.close();
  }
}

final class _MediaSession implements SystemMediaSession {
  final calls = <String>[];

  @override
  void bindControls(SystemMediaControls controls) => calls.add('bind');

  @override
  Future<void> updateMetadata(MusicTrack? track) async => calls.add('metadata');

  @override
  Future<void> updateQueueMetadata(
    List<MusicTrack> tracks,
    int currentIndex,
  ) async => calls.add('queue');

  @override
  Future<void> updatePlaybackState(
    PlaybackState state, {
    bool canGoNext = false,
    bool canGoPrevious = false,
  }) async => calls.add('state');

  @override
  Future<void> dispose() async => calls.add('dispose');
}

final class _FailingEqualizer implements AudioEqualizerBackend {
  int calls = 0;

  @override
  Future<void> apply(EqualizerSettings settings) async {
    calls++;
    throw StateError('Native equalizer settings were not confirmed');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late SharedPreferencesStorePlatform previousStore;
  late _PreferenceStore store;
  late AppPreferences preferences;
  late Directory directory;
  late Directory support;
  late String databasePath;
  late MusicDatabase service;
  late BackupRestoreMaintenanceLease lease;
  late PlaybackSessionSnapshot session;
  late AppProcessServices process;
  late _MediaSession mediaSession;
  late _ForbiddenGateway gateway;
  late List<_Engine> engines;
  late List<PreparedAppGraph> candidates;
  late List<MusicDatabase> candidateConnections;
  late int audioCreations;
  late int mediaCreations;
  late int inboxCreations;

  setUp(() async {
    previousStore = SharedPreferencesStorePlatform.instance;
    SharedPreferences.setMockInitialValues({});
    store = _PreferenceStore();
    SharedPreferencesStorePlatform.instance = store;
    preferences = await AppPreferences.load();
    directory = await Directory.systemTemp.createTemp(
      'tuneberth-prepared-graph-',
    );
    support = Directory(p.join(directory.path, 'uncreated-support'));
    databasePath = p.join(directory.path, 'library.db');
    service = await MusicDatabase.open(customPath: databasePath);
    await service.upsertTracks([_local, _cloud, _unresolved]);
    await service.setFavorites([_local.id, _unresolved.id], true);
    await service.createPlaylistWithTracks('恢复前歌单', [
      _cloud.id,
      _unresolved.id,
      _local.id,
    ]);
    await service.recordPlayback(
      _local.id,
      positionMs: 123,
      incrementPlayCount: true,
    );
    await service.setLocalSources(['/authoritative-local-root']);
    await preferences.setLocalFolders(['/stale-preference-root']);
    await preferences.setVolume(0.37);
    await preferences.setMuted(true);
    await preferences.setPlaybackMode('shuffle');
    await preferences.setPlaybackRate(1.25);
    await preferences.setAudioOutputDevice('prepared-device');
    session = PlaybackSessionSnapshot(
      queueIds: [_local.id, _cloud.id, _local.id, _unresolved.id],
      currentIndex: 2,
      position: const Duration(microseconds: 1234567),
      nextUpIds: [_unresolved.id, _cloud.id],
      shuffle: PlaybackShuffleSnapshot(
        historyIds: [_local.id, _cloud.id, _local.id],
        cursor: 2,
        remainingIds: [_unresolved.id, _cloud.id],
      ),
    );
    await preferences.setPlaybackSession(session);
    lease = await service.acquireBackupRestoreMaintenance(
      bootId: 'prepared-test',
      connectionId: 'host',
      nonce: 'first',
    );
    store.writes.clear();
    engines = [];
    candidates = [];
    candidateConnections = [];
    gateway = _ForbiddenGateway();
    mediaSession = _MediaSession();
    audioCreations = 0;
    mediaCreations = 0;
    inboxCreations = 0;
    process = AppProcessServices(
      createMediaSession: () async {
        mediaCreations++;
        return mediaSession;
      },
      createAndroidAudioOpen: () {
        inboxCreations++;
        throw StateError('Prepared graph acquired the Android inbox');
      },
    );
  });

  tearDown(() async {
    for (final engine in engines) {
      engine.failDispose = false;
      engine.failVolume = false;
      final gate = engine.volumeGate;
      if (gate != null && !gate.isCompleted) gate.complete();
    }
    for (final candidate in candidates) {
      await candidate.close();
    }
    await process.close();
    for (final connection in candidateConnections) {
      await connection.close();
    }
    await service.close();
    await directory.delete(recursive: true);
    SharedPreferencesStorePlatform.instance = previousStore;
  });

  AppGraphEnvironment environment({
    _Engine? engine,
    AudioEqualizerBackend? equalizer,
  }) => AppGraphEnvironment(
    loadPreferences: () async => preferences,
    openDatabase: () async {
      final database = await MusicDatabase.open(customPath: databasePath);
      candidateConnections.add(database);
      return database;
    },
    supportDirectory: () async => support,
    decorateGateway: (_) => gateway,
    createAudio: (receivedGateway) async {
      expect(identical(receivedGateway, gateway), isTrue);
      audioCreations++;
      final selected = engine ?? _Engine();
      engines.add(selected);
      return AppGraphAudio(engine: selected, equalizer: equalizer);
    },
  );

  Future<PreparedAppGraph> prepare({
    _Engine? engine,
    BackupRestoreMaintenanceLease? capability,
    AudioEqualizerBackend? equalizer,
  }) async {
    final graph = await AppDependencies.prepareLive(
      process: process,
      maintenanceLease: capability ?? lease,
      environment: environment(engine: engine, equalizer: equalizer),
    );
    candidates.add(graph);
    return graph;
  }

  Future<Uint8List> databaseAndPreferencesBytes() async =>
      const BackupArchiveCodec().encode(
        BackupArchive(
          sourceLibraryId: '22222222222222222222222222222222',
          createdAtMillis: 1,
          database: await service.getBackupSnapshot(),
          preferences: await preferences.exportSnapshot(),
        ),
      );

  void expectNoOrdinaryWork() {
    expect(gateway.calls, isEmpty);
    expect(inboxCreations, 0);
    expect(mediaSession.calls, isEmpty);
    for (final engine in engines) {
      expect(engine.mediaIo, isEmpty);
    }
  }

  test('real prepared graph and close preserve logical backup and preference bytes without ordinary work', () async {
    final before = await databaseAndPreferencesBytes();
    final beforePreferences = await store.durableBytes();
    final graph = await prepare();
    expect(graph.phase, RuntimeGraphPhase.prepared);
    expect(graph.snapshot.catalog.tracks.map((track) => track.id).toSet(), {
      _local.id,
      _cloud.id,
      _unresolved.id,
    });
    expect(graph.snapshot.catalog.favoriteIds, {_local.id, _unresolved.id});
    expect(graph.snapshot.catalog.playlists.single.trackIds, [
      _cloud.id,
      _unresolved.id,
      _local.id,
    ]);
    expect(graph.snapshot.local.roots, ['/authoritative-local-root']);
    expect(graph.session!.encode(), session.encode());
    expect(graph.session!.position.inMicroseconds, 1234567);
    expect(
      engines.single.configuration,
      containsAll([
        'volume:0.37',
        'muted:true',
        'device:prepared-device',
        'rate:1.25',
        'devices',
      ]),
    );
    expect(mediaCreations, 1);
    expectNoOrdinaryWork();

    // A queued engine completion must not publish or begin successor/history
    // work merely because the object graph has been constructed.
    engines.single.events.add(
      PlaybackState(
        status: PlaybackStatus.completed,
        trackId: _cloud.id,
        position: const Duration(seconds: 2),
      ),
    );
    await Future<void>.delayed(Duration.zero);
    expectNoOrdinaryWork();
    expect(await databaseAndPreferencesBytes(), orderedEquals(before));
    expect(await store.durableBytes(), beforePreferences);
    expect(store.writes, isEmpty);
    expect(await support.exists(), isFalse);

    await graph.close();
    expect(graph.phase, RuntimeGraphPhase.retired);
    expect(engines.single.disposeCalls, 1);
    expectNoOrdinaryWork();
    expect(await databaseAndPreferencesBytes(), orderedEquals(before));
    expect(await store.durableBytes(), beforePreferences);
    expect(store.writes, isEmpty);
    expect((await service.getBackupRestoreMaintenance()).activeLease, lease);
    expect(await support.exists(), isFalse);

    final second = await prepare();
    expect(mediaCreations, 1);
    await second.close();
    expectNoOrdinaryWork();
  });

  test('real prepared graph preserves persistent missing-source occurrences without media work', () async {
    const reference = RestoredTrackReference(
      libraryId: '33333333333333333333333333333333',
      trackId: 'deleted:trackless',
    );
    final missingId = reference.mappedId;
    session = PlaybackSessionSnapshot(
      queueIds: [_local.id, missingId, _cloud.id, missingId],
      currentIndex: 3,
      position: const Duration(microseconds: 1234567),
      nextUpIds: [_cloud.id, _local.id],
      shuffle: PlaybackShuffleSnapshot(
        historyIds: [_local.id, missingId, _cloud.id, missingId],
        cursor: 3,
        remainingIds: [_local.id, _cloud.id],
      ),
    );
    await preferences.setPlaybackSession(session);
    final snapshot = await service.getBackupSnapshot();
    await service.commitBackupRestore(
      BackupRestoreDatabaseRequest(
        archiveDigest: 'a' * 64,
        sourceLibraryId: reference.libraryId,
        incoming: MusicDatabaseBackupSnapshot(
          catalogRevision: 0,
          localRevision: 0,
          tracks: const [],
          favorites: const [],
          playlists: const [],
          playlistItems: const [],
          history: const [],
          localRoots: null,
          reservedIdentityIds: const {},
        ),
        expectedCatalogRevision: snapshot.catalogRevision,
        expectedLocalRevision: snapshot.localRevision,
        preferencesPayload: BackupArchiveCodec.encodePreferences(
          await preferences.exportSnapshot(),
        ),
        maintenanceLease: lease,
        trackReferences: {missingId: reference},
      ),
    );
    await service.completeBackupRestore('a' * 64, maintenanceLease: lease);
    store.writes.clear();
    final before = await databaseAndPreferencesBytes();
    final beforePreferences = await store.durableBytes();
    final graph = await prepare();
    expect(graph.phase, RuntimeGraphPhase.prepared);
    expect(graph.snapshot.trackReferences[missingId], reference);
    expect(graph.snapshot.catalog.tracks, hasLength(3));
    expect(graph.session!.encode(), session.encode());
    expectNoOrdinaryWork();
    await graph.close();
    expectNoOrdinaryWork();
    expect(await databaseAndPreferencesBytes(), orderedEquals(before));
    expect(await store.durableBytes(), beforePreferences);
    expect(store.writes, isEmpty);
  });

  test(
    'a mismatched capability fails before acquiring audio or media services',
    () async {
      final before = await databaseAndPreferencesBytes();
      final wrong = BackupRestoreMaintenanceLease(
        bootId: lease.bootId,
        connectionId: lease.connectionId,
        generation: lease.generation,
        token: lease.token,
        nonce: 'other-attempt',
      );
      await expectLater(
        prepare(capability: wrong),
        throwsA(isA<BackupRestoreException>()),
      );
      expect(audioCreations, 0);
      expect(mediaCreations, 0);
      expectNoOrdinaryWork();
      expect(await databaseAndPreferencesBytes(), orderedEquals(before));
      expect(store.writes, isEmpty);
      expect((await service.getBackupRestoreMaintenance()).activeLease, lease);
    },
  );

  test(
    'an exact capability with a pending preference journal cannot prepare',
    () async {
      final incoming = MusicDatabaseBackupSnapshot(
        catalogRevision: 0,
        localRevision: 0,
        tracks: const [],
        favorites: const [],
        playlists: const [],
        playlistItems: const [],
        history: const [],
        localRoots: null,
        reservedIdentityIds: const [],
      );
      final current = await service.getBackupSnapshot();
      final preferencesPayload = BackupArchiveCodec.encodePreferences(
        await preferences.exportSnapshot(),
      );
      await service.commitBackupRestore(
        BackupRestoreDatabaseRequest(
          archiveDigest: List.filled(64, 'a').join(),
          sourceLibraryId: '33333333333333333333333333333333',
          incoming: incoming,
          expectedCatalogRevision: current.catalogRevision,
          expectedLocalRevision: current.localRevision,
          preferencesPayload: preferencesPayload,
          maintenanceLease: lease,
        ),
      );
      final before = await databaseAndPreferencesBytes();
      await expectLater(prepare(), throwsA(isA<BackupRestoreException>()));
      expect(audioCreations, 0);
      expect(mediaCreations, 0);
      expectNoOrdinaryWork();
      expect(await databaseAndPreferencesBytes(), orderedEquals(before));
      expect(store.writes, isEmpty);
      final state = await service.getBackupRestoreMaintenance();
      expect(state.activeLease, lease);
      expect(state.pendingDigest, List.filled(64, 'a').join());
    },
  );

  test('capability release during native setup invalidates preparation and drains resources', () async {
    final before = await databaseAndPreferencesBytes();
    final engine = _Engine()..volumeGate = Completer<void>();
    final preparing = prepare(engine: engine);
    final result = expectLater(
      preparing,
      throwsA(isA<BackupRestoreException>()),
    );
    await engine.volumeEntered.future;
    await service.releaseBackupRestoreMaintenance(lease);
    engine.volumeGate!.complete();
    await result;
    expect(engine.disposed, isTrue);
    expectNoOrdinaryWork();
    expect(await databaseAndPreferencesBytes(), orderedEquals(before));
    expect(store.writes, isEmpty);
    expect((await service.getBackupRestoreMaintenance()).activeLease, isNull);
    // Rollback releases its exact dormant media reservation.
    final direct = await process.acquireMediaSession(activate: false);
    await direct.dispose();
    expectNoOrdinaryWork();
  });

  test(
    'changed durable preferences during setup cannot publish a stale candidate',
    () async {
      final engine = _Engine()..volumeGate = Completer<void>();
      final preparing = prepare(engine: engine);
      final result = expectLater(
        preparing,
        throwsA(isA<BackupRestoreException>()),
      );
      await engine.volumeEntered.future;
      await preferences.setVolume(0.62);
      final changed = await databaseAndPreferencesBytes();
      final changedPreferences = await store.durableBytes();
      store.writes.clear();
      engine.volumeGate!.complete();
      await result;
      expect(engine.disposed, isTrue);
      expectNoOrdinaryWork();
      expect(await databaseAndPreferencesBytes(), orderedEquals(changed));
      expect(await store.durableBytes(), changedPreferences);
      expect(store.writes, isEmpty);
      expect((await service.getBackupRestoreMaintenance()).activeLease, lease);
    },
  );

  test(
    'unconfirmed native settings fail preparation without writing its session',
    () async {
      final before = await databaseAndPreferencesBytes();
      final engine = _Engine()..failVolume = true;
      await expectLater(prepare(engine: engine), throwsStateError);
      expect(engine.disposed, isTrue);
      expectNoOrdinaryWork();
      expect(await databaseAndPreferencesBytes(), orderedEquals(before));
      expect(store.writes, isEmpty);
      expect((await service.getBackupRestoreMaintenance()).activeLease, lease);
      final graph = await prepare();
      await graph.close();
      expectNoOrdinaryWork();
    },
  );

  test('unconfirmed native disposal blocks another graph until the exact candidate retires', () async {
    final before = await databaseAndPreferencesBytes();
    final engine = _Engine()..failDispose = true;
    final graph = await prepare(engine: engine);
    await expectLater(graph.close(), throwsStateError);
    expect(engine.disposeCalls, 1);
    expect(engine.disposed, isFalse);
    await expectLater(prepare(), throwsStateError);
    expect(audioCreations, 1);
    expectNoOrdinaryWork();
    expect(await databaseAndPreferencesBytes(), orderedEquals(before));
    expect(store.writes, isEmpty);
    expect((await service.getBackupRestoreMaintenance()).activeLease, lease);

    engine.failDispose = false;
    await graph.close();
    expect(engine.disposed, isTrue);
    final replacement = await prepare();
    await replacement.close();
    expectNoOrdinaryWork();
    expect(await databaseAndPreferencesBytes(), orderedEquals(before));
    expect(store.writes, isEmpty);
  });

  test(
    'process close owns and retires an otherwise unclosed candidate',
    () async {
      final before = await databaseAndPreferencesBytes();
      final beforePreferences = await store.durableBytes();
      final graph = await prepare();
      expect(graph.phase, RuntimeGraphPhase.prepared);
      expect(engines.single.disposed, isFalse);
      await process.close();
      expect(graph.phase, RuntimeGraphPhase.retired);
      expect(engines.single.disposed, isTrue);
      expect(engines.single.disposeCalls, 1);
      expect(mediaSession.calls, ['dispose']);
      expect(gateway.calls, isEmpty);
      expect(inboxCreations, 0);
      expect(engines.single.mediaIo, isEmpty);
      expect(await databaseAndPreferencesBytes(), orderedEquals(before));
      expect(await store.durableBytes(), beforePreferences);
      expect(store.writes, isEmpty);
      expect((await service.getBackupRestoreMaintenance()).activeLease, lease);
      await graph.close();
      expect(engines.single.disposeCalls, 1);
    },
  );

  test('failed construction retains native rollback and database until process shutdown confirms release', () async {
    final before = await databaseAndPreferencesBytes();
    final beforePreferences = await store.durableBytes();
    final engine = _Engine()
      ..failVolume = true
      ..failDispose = true;
    await expectLater(prepare(engine: engine), throwsStateError);
    expect(candidates, isEmpty);
    expect(engine.disposeCalls, 1);
    expect(engine.disposed, isFalse);
    expect(candidateConnections, hasLength(1));
    final retainedDatabase = candidateConnections.single;
    // Cleanup must retain data dependencies while the exact native reader's
    // release is unconfirmed, even though no candidate was returned.
    expect((await retainedDatabase.getCatalogSnapshot()).tracks, hasLength(3));
    await expectLater(prepare(), throwsStateError);
    expect(audioCreations, 1);
    expect(candidateConnections, hasLength(1));
    expectNoOrdinaryWork();
    await expectLater(process.close(), throwsStateError);
    expect(engine.disposeCalls, 2);
    expect(mediaSession.calls, isEmpty);
    expect((await retainedDatabase.getCatalogSnapshot()).tracks, hasLength(3));

    engine.failDispose = false;
    await process.close();
    expect(engine.disposeCalls, 3);
    expect(engine.disposed, isTrue);
    await expectLater(
      retainedDatabase.getCatalogSnapshot(),
      throwsA(
        isA<DatabaseException>().having(
          (error) => error.isDatabaseClosedError(),
          'database physically closed',
          isTrue,
        ),
      ),
    );
    expect(mediaSession.calls, ['dispose']);
    expect(gateway.calls, isEmpty);
    expect(inboxCreations, 0);
    expect(engine.mediaIo, isEmpty);
    expect(await databaseAndPreferencesBytes(), orderedEquals(before));
    expect(await store.durableBytes(), beforePreferences);
    expect(store.writes, isEmpty);
    expect((await service.getBackupRestoreMaintenance()).activeLease, lease);
  });

  test('failed candidate cleanup can recover in the same process before preparing again', () async {
    final before = await databaseAndPreferencesBytes();
    final beforePreferences = await store.durableBytes();
    final engine = _Engine()
      ..failVolume = true
      ..failDispose = true;
    await expectLater(prepare(engine: engine), throwsStateError);
    final retainedDatabase = candidateConnections.single;
    await expectLater(process.retryFailedGraphCleanup(), throwsStateError);
    expect(engine.disposeCalls, 2);
    expect((await retainedDatabase.getCatalogSnapshot()).tracks, hasLength(3));
    expect((await service.getBackupRestoreMaintenance()).activeLease, lease);
    expect(mediaSession.calls, isEmpty);
    await expectLater(prepare(), throwsStateError);
    expect(candidateConnections, hasLength(1));

    engine.failDispose = false;
    await process.retryFailedGraphCleanup();
    expect(engine.disposeCalls, 3);
    expect(engine.disposed, isTrue);
    await expectLater(
      retainedDatabase.getCatalogSnapshot(),
      throwsA(
        isA<DatabaseException>().having(
          (error) => error.isDatabaseClosedError(),
          'failed candidate database physically closed',
          isTrue,
        ),
      ),
    );
    final replacement = await prepare();
    expect(replacement.phase, RuntimeGraphPhase.prepared);
    expect(audioCreations, 2);
    await replacement.close();
    expect(mediaSession.calls, isEmpty);
    expectNoOrdinaryWork();
    expect(await databaseAndPreferencesBytes(), orderedEquals(before));
    expect(await store.durableBytes(), beforePreferences);
    expect(store.writes, isEmpty);
    expect((await service.getBackupRestoreMaintenance()).activeLease, lease);
  });

  test('live graph residence prevents candidate audio construction until native retirement completes', () async {
    final before = await databaseAndPreferencesBytes();
    // Exercise the exact resident ownership primitive used by createLive,
    // avoiding normal-startup auth and offline workers in this fault test.
    final oldEngine = _Engine();
    engines.add(oldEngine);
    final oldDatabase = await MusicDatabase.open(customPath: databasePath);
    candidateConnections.add(oldDatabase);
    late AppGraphResidence resident;
    Future<void> retireOldGraph() async {
      await oldEngine.dispose();
      await oldDatabase.close();
      resident.release();
    }

    final construction = process.retainGraphConstruction(retireOldGraph);
    resident = construction.completeRetained(retireOldGraph);
    await expectLater(prepare(), throwsStateError);
    expect(audioCreations, 0);
    expect(mediaCreations, 0);
    expect(candidateConnections, hasLength(1));
    expect(oldEngine.disposeCalls, 0);
    expectNoOrdinaryWork();

    await retireOldGraph();
    expect(oldEngine.disposed, isTrue);
    await expectLater(
      oldDatabase.getCatalogSnapshot(),
      throwsA(
        isA<DatabaseException>().having(
          (error) => error.isDatabaseClosedError(),
          'old graph database physically closed',
          isTrue,
        ),
      ),
    );
    final graph = await prepare();
    expect(audioCreations, 1);
    await graph.close();
    expectNoOrdinaryWork();
    expect(await databaseAndPreferencesBytes(), orderedEquals(before));
    expect(store.writes, isEmpty);
    expect((await service.getBackupRestoreMaintenance()).activeLease, lease);
  });

  test('a supported DSP backend failure prevents candidate readiness and drains acquired audio', () async {
    final before = await databaseAndPreferencesBytes();
    final backend = _FailingEqualizer();
    await expectLater(prepare(equalizer: backend), throwsStateError);
    expect(backend.calls, 1);
    expect(candidates, isEmpty);
    expect(engines.single.disposed, isTrue);
    expect(mediaCreations, 0);
    expectNoOrdinaryWork();
    expect(await databaseAndPreferencesBytes(), orderedEquals(before));
    expect(store.writes, isEmpty);
    expect((await service.getBackupRestoreMaintenance()).activeLease, lease);
    final replacement = await prepare();
    await replacement.close();
    expectNoOrdinaryWork();
  });
}
