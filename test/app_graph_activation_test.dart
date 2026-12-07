import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:tuneberth/app/app_dependencies.dart';
import 'package:tuneberth/app/app_graph_environment.dart';
import 'package:tuneberth/app/app_process_services.dart';
import 'package:tuneberth/app/prepared_app_graph.dart';
import 'package:tuneberth/core/backup/backup_restore_identity.dart';
import 'package:tuneberth/core/lifecycle/runtime_graph_lifecycle.dart';
import 'package:tuneberth/core/network/cloud115_gateway.dart';
import 'package:tuneberth/core/storage/app_preferences.dart';
import 'package:tuneberth/core/storage/music_database.dart';
import 'package:tuneberth/core/storage/music_database_restore.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/offline/data/offline_directory_lease.dart';
import 'package:tuneberth/features/offline/domain/offline_downloads.dart';
import 'package:tuneberth/features/playback/domain/playback_engine.dart';
import 'package:tuneberth/features/playback/domain/playback_session_snapshot.dart';
import 'package:tuneberth/features/playback/domain/playback_source.dart';
import 'package:tuneberth/features/playback/domain/system_media_session.dart';
import 'package:tuneberth/features/playback/presentation/playback_coordinator.dart';

const _local = MusicTrack(
  id: 'local:activation',
  sourceId: 'activation',
  sourceType: MusicSourceType.local,
  title: 'Local activation track',
  filePath: '/must-not-open/activation.flac',
  duration: Duration(microseconds: 9234567),
  extension: 'flac',
);
const _cloud = MusicTrack(
  id: '115:activation',
  sourceId: 'activation',
  sourceType: MusicSourceType.cloud115,
  title: 'Cloud activation track',
  pickCode: 'must-not-resolve',
  extension: 'flac',
);
const _origin = RestoredTrackOrigin(
  libraryId: '11111111111111111111111111111111',
  trackId: 'local:other-device',
  sourceType: MusicSourceType.local,
);
final _unresolved = MusicTrack(
  id: backupRestoredTrackId(_origin.libraryId, _origin.trackId),
  sourceId: 'other-device',
  sourceType: MusicSourceType.unresolved,
  title: 'Retained restored identity',
  filePath: '/must-not-trust/other-device.flac',
  extension: 'flac',
  restoredFrom: _origin,
);

/// Activation may register identity hints, but cannot contact the cloud.
final class _Gateway implements Cloud115Gateway {
  final registeredIds = <String>[];
  final forbiddenCalls = <Symbol>[];

  @override
  int get sessionEpoch => 0;

  @override
  void registerKnownTrack(MusicTrack track) => registeredIds.add(track.id);

  @override
  dynamic noSuchMethod(Invocation invocation) {
    forbiddenCalls.add(invocation.memberName);
    throw StateError(
      'Activation attempted cloud work: ${invocation.memberName}',
    );
  }
}

/// Native settings and disposal are allowed; source/timeline work is forbidden.
final class _Engine implements PlaybackEngine, PlaybackRateControl {
  final events = StreamController<PlaybackState>.broadcast(sync: true);
  final mediaIo = <String>[];
  int disposeCalls = 0;

  @override
  Stream<PlaybackState> get states => events.stream;

  @override
  bool get supportsPlaybackRate => true;

  @override
  double playbackRate = 1;

  Never _forbidden(String operation) {
    mediaIo.add(operation);
    throw StateError('Activation attempted media I/O: $operation');
  }

  @override
  Future<void> load(
    PlaybackSource source, {
    Duration position = Duration.zero,
  }) async => _forbidden('load');

  @override
  Future<void> play() async => _forbidden('play');

  @override
  Future<void> pause() async => _forbidden('pause');

  @override
  Future<void> seek(Duration position) async => _forbidden('seek');

  @override
  Future<void> stop() async => _forbidden('stop');

  @override
  Future<void> setVolume(double volume) async {}

  @override
  Future<void> setMuted(bool muted) async {}

  @override
  Future<List<AudioOutputDeviceInfo>> listAudioDevices() async => const [
    AudioOutputDeviceInfo(id: 'activation-device', label: 'Activation device'),
  ];

  @override
  Future<void> setAudioDevice(String deviceId) async {}

  @override
  Future<void> setPlaybackRate(double rate) async => playbackRate = rate;

  @override
  Future<void> dispose() async {
    disposeCalls++;
    if (disposeCalls == 1) await events.close();
  }
}

final class _MediaSession implements SystemMediaSession {
  final queueEntered = Completer<void>();
  final publishedQueues = <({List<String> ids, int index})>[];
  final publishedStates = <PlaybackState>[];
  final publishedMetadata = <MusicTrack?>[];
  Completer<void>? queueGate;
  int failedQueueAcknowledgements = 0;
  int nonemptyQueueAttempts = 0;
  int bindCalls = 0;
  int disposeCalls = 0;

  @override
  void bindControls(SystemMediaControls controls) => bindCalls++;

  @override
  Future<void> updateMetadata(MusicTrack? track) async {
    publishedMetadata.add(track);
  }

  @override
  Future<void> updateQueueMetadata(
    List<MusicTrack> tracks,
    int currentIndex,
  ) async {
    publishedQueues.add((
      ids: tracks.map((track) => track.id).toList(),
      index: currentIndex,
    ));
    if (tracks.isEmpty) return;
    nonemptyQueueAttempts++;
    if (!queueEntered.isCompleted) queueEntered.complete();
    await queueGate?.future;
    if (failedQueueAcknowledgements > 0) {
      failedQueueAcknowledgements--;
      throw StateError('System media queue publication was not acknowledged');
    }
  }

  @override
  Future<void> updatePlaybackState(
    PlaybackState state, {
    bool canGoNext = false,
    bool canGoPrevious = false,
  }) async {
    publishedStates.add(state);
  }

  @override
  Future<void> dispose() async => disposeCalls++;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory directory;
  late Directory support;
  late Directory offline;
  late String databasePath;
  late MusicDatabase service;
  late AppPreferences preferences;
  late BackupRestoreMaintenanceLease lease;
  late PlaybackSessionSnapshot session;
  late AppProcessServices process;
  late _Gateway gateway;
  late _MediaSession media;
  late List<_Engine> engines;
  late List<PreparedAppGraph> candidates;
  late List<MusicDatabase> candidateConnections;
  late int audioCreations;
  late int mediaCreations;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    preferences = await AppPreferences.load();
    directory = await Directory.systemTemp.createTemp(
      'tuneberth-graph-activation-',
    );
    support = Directory(p.join(directory.path, 'support'));
    offline = Directory(p.join(support.path, 'offline_audio'));
    databasePath = p.join(directory.path, 'library.db');
    service = await MusicDatabase.open(customPath: databasePath);
    await service.upsertTracks([_local, _cloud, _unresolved]);
    await service.setLocalSources([p.join(directory.path, 'library-root')]);
    await preferences.setLocalFolders([p.join(directory.path, 'stale-root')]);
    await preferences.setVolume(0.37);
    await preferences.setMuted(true);
    await preferences.setPlaybackMode('shuffle');
    await preferences.setPlaybackRate(1.25);
    await preferences.setAudioOutputDevice('activation-device');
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
      bootId: 'activation-test',
      connectionId: 'host',
      nonce: 'first',
    );
    gateway = _Gateway();
    media = _MediaSession();
    engines = [];
    candidates = [];
    candidateConnections = [];
    audioCreations = 0;
    mediaCreations = 0;
    // Desktop activation must not instantiate an Android inbox.
    process = AppProcessServices(
      createMediaSession: () async {
        mediaCreations++;
        return media;
      },
    );
  });

  tearDown(() async {
    final gate = media.queueGate;
    if (gate != null && !gate.isCompleted) gate.complete();
    for (final candidate in candidates) {
      await candidate.close();
    }
    await process.close();
    for (final connection in candidateConnections) {
      await connection.close();
    }
    await service.close();
    await directory.delete(recursive: true);
  });

  Future<PreparedAppGraph> prepare() async {
    final graph = await AppDependencies.prepareLive(
      process: process,
      maintenanceLease: lease,
      environment: AppGraphEnvironment(
        loadPreferences: () async => preferences,
        openDatabase: () async {
          final connection = await MusicDatabase.open(customPath: databasePath);
          candidateConnections.add(connection);
          return connection;
        },
        supportDirectory: () async => support,
        decorateGateway: (_) => gateway,
        createAudio: (receivedGateway) async {
          expect(identical(receivedGateway, gateway), isTrue);
          audioCreations++;
          final engine = _Engine();
          engines.add(engine);
          return AppGraphAudio(engine: engine);
        },
      ),
    );
    candidates.add(graph);
    return graph;
  }

  Future<int> maintenanceGeneration() async {
    final observer = await databaseFactoryFfi.openDatabase(
      databasePath,
      options: OpenDatabaseOptions(readOnly: true, singleInstance: false),
    );
    try {
      final rows = await observer.query('backup_restore_maintenance_state');
      return rows.single['generation'] as int;
    } finally {
      await observer.close();
    }
  }

  void expectNoSourceWork() {
    expect(gateway.forbiddenCalls, isEmpty);
    for (final engine in engines) {
      expect(engine.mediaIo, isEmpty);
    }
  }

  Future<void> expectMaintenanceReleased() async {
    expect((await service.getBackupRestoreMaintenance()).blocked, isFalse);
    expect(await maintenanceGeneration(), lease.generation);
    await service.confirmPreparedGraphMaintenanceReleased(lease);
  }

  Future<void> expectOfflineOwned() =>
      expectLater(OfflineDirectoryLease.acquire(offline), throwsStateError);

  test('activation releases the exact maintenance and preserves the full session without opening a source', () async {
    final candidate = await prepare();
    expect(candidate.phase, RuntimeGraphPhase.prepared);
    expect((await service.getBackupRestoreMaintenance()).activeLease, lease);
    expect(await support.exists(), isFalse);
    expect(media.bindCalls, 0);
    expectNoSourceWork();

    final dependencies = await candidate.activate();
    expect(candidate.phase, RuntimeGraphPhase.active);
    await expectMaintenanceReleased();
    final playback = dependencies.playbackCoordinator;
    expect(playback.queue.map((track) => track.id), session.queueIds);
    expect(playback.queueIndex, session.currentIndex);
    expect(playback.currentTrack!.id, _local.id);
    expect(playback.position.inMicroseconds, 1234567);
    expect(playback.status, PlaybackStatus.paused);
    expect(playback.mode, PlaybackMode.shuffle);
    expect(media.publishedQueues.single.ids, session.queueIds);
    expect(media.publishedQueues.single.index, session.currentIndex);
    expect(media.publishedMetadata.single!.id, _local.id);
    expect(media.publishedStates.single.position.inMicroseconds, 1234567);
    expect(media.publishedStates.single.status, PlaybackStatus.paused);
    expect(
      dependencies.offlineDownloads!.connectionState,
      OfflineConnectionState.ready,
    );
    expect(dependencies.offlineDirectory!.available, isTrue);
    await expectOfflineOwned();
    expect(gateway.registeredIds, contains(_cloud.id));
    expectNoSourceWork();

    // Persist the live in-memory state to prove next-up and shuffle were
    // preserved through activation, including both occurrences of local.
    await playback.flushSession(requireConfirmation: true);
    expect(preferences.playbackSession!.encode(), session.encode());
    final publicationCount = media.nonemptyQueueAttempts;
    expect(identical(await candidate.activate(), dependencies), isTrue);
    expect(media.nonemptyQueueAttempts, publicationCount);
    await candidate.close();
    expect(candidate.phase, RuntimeGraphPhase.active);
    expect(engines.single.disposeCalls, 0);
    expect(audioCreations, 1);
    expect(mediaCreations, 1);
    expectNoSourceWork();

    await process.close();
    await process.close();
    expect(engines.single.disposeCalls, 1);
    expect(media.disposeCalls, 1);
    final released = await OfflineDirectoryLease.acquire(offline);
    await released.release();
    expectNoSourceWork();
  });

  test('a failed media acknowledgement retries the same candidate and retained directory owner after maintenance release', () async {
    media.failedQueueAcknowledgements = 1;
    final candidate = await prepare();
    await expectLater(candidate.activate(), throwsStateError);
    expect(candidate.phase, RuntimeGraphPhase.activating);
    await expectMaintenanceReleased();
    expect(audioCreations, 1);
    expect(mediaCreations, 1);
    expect(media.nonemptyQueueAttempts, 1);
    expect(media.bindCalls, 1);
    expect(engines.single.disposeCalls, 0);
    expectNoSourceWork();
    // The real manager keeps its exclusive lease while publication is
    // unconfirmed; a competing owner cannot acquire the same directory.
    await expectOfflineOwned();
    final marker = File(p.join(offline.path, '.tuneberth-offline-store.json'));
    final retainedStore = await marker.readAsString();

    final dependencies = await candidate.activate();
    expect(candidate.phase, RuntimeGraphPhase.active);
    expect(audioCreations, 1);
    expect(mediaCreations, 1);
    expect(media.bindCalls, 1);
    expect(media.nonemptyQueueAttempts, 2);
    expect(await marker.readAsString(), retainedStore);
    expect(
      dependencies.offlineDownloads!.connectionState,
      OfflineConnectionState.ready,
    );
    await expectOfflineOwned();
    await expectMaintenanceReleased();
    await dependencies.playbackCoordinator.flushSession(
      requireConfirmation: true,
    );
    expect(preferences.playbackSession!.encode(), session.encode());
    expectNoSourceWork();
  });

  test('candidate close drains pending media publication without exposing live dependencies', () async {
    media.queueGate = Completer<void>();
    final candidate = await prepare();
    AppDependencies? exposed;
    final activating = candidate.activate().then((value) {
      exposed = value;
      return value;
    });
    final activationFailure = expectLater(activating, throwsStateError);
    await media.queueEntered.future;
    await expectMaintenanceReleased();
    var closed = false;
    final closing = candidate.close().then((_) => closed = true);
    await Future<void>.delayed(Duration.zero);
    expect(closed, isFalse);
    expect(exposed, isNull);
    expect(engines.single.disposeCalls, 0);
    expect(candidate.phase, RuntimeGraphPhase.activating);
    expectNoSourceWork();

    media.queueGate!.complete();
    await activationFailure;
    await closing;
    expect(closed, isTrue);
    expect(exposed, isNull);
    expect(candidate.phase, RuntimeGraphPhase.retired);
    expect(engines.single.disposeCalls, 1);
    expect(media.disposeCalls, 0);
    await expectLater(candidate.activate(), throwsStateError);
    expect(preferences.playbackSession!.encode(), session.encode());
    final released = await OfflineDirectoryLease.acquire(offline);
    await released.release();
    await process.close();
    expect(engines.single.disposeCalls, 1);
    expect(media.disposeCalls, 1);
    expectNoSourceWork();
  });

  test('an intervening maintenance generation rejects a candidate even after the new lease is released', () async {
    media.failedQueueAcknowledgements = 1;
    final candidate = await prepare();
    await expectLater(candidate.activate(), throwsStateError);
    await expectMaintenanceReleased();
    final replacement = await service.acquireBackupRestoreMaintenance(
      bootId: 'activation-test',
      connectionId: 'another-host',
      nonce: 'intervening',
    );
    expect(replacement.generation, lease.generation + 1);
    await service.releaseBackupRestoreMaintenance(replacement);
    expect((await service.getBackupRestoreMaintenance()).blocked, isFalse);

    await expectLater(
      candidate.activate(),
      throwsA(
        isA<BackupRestoreException>().having(
          (error) => error.stale,
          'stale',
          isTrue,
        ),
      ),
    );
    expect(candidate.phase, RuntimeGraphPhase.activating);
    expect(media.nonemptyQueueAttempts, 1);
    expect(audioCreations, 1);
    expect(mediaCreations, 1);
    expect(await maintenanceGeneration(), replacement.generation);
    expectNoSourceWork();
    await candidate.close();
    expect(candidate.phase, RuntimeGraphPhase.retired);
    expect(engines.single.disposeCalls, 1);
    expect(preferences.playbackSession!.encode(), session.encode());
    expectNoSourceWork();
  });

  test('an offline directory initialization failure remains explicit and retries without duplicate owners', () async {
    await support.create();
    final blocker = File(offline.path);
    await blocker.writeAsString('not an offline directory');
    final candidate = await prepare();
    await expectLater(
      candidate.activate(),
      throwsA(isA<FileSystemException>()),
    );
    expect(candidate.phase, RuntimeGraphPhase.activating);
    await expectMaintenanceReleased();
    expect(media.bindCalls, 0);
    expect(media.nonemptyQueueAttempts, 0);
    expect(gateway.registeredIds, isEmpty);
    expect(audioCreations, 1);
    expect(engines.single.disposeCalls, 0);
    expectNoSourceWork();

    // Repair the real filesystem boundary, then retry this candidate. The
    // previous coordinator attempt must have relinquished its lifecycle lock.
    await blocker.delete();
    final dependencies = await candidate.activate();
    expect(candidate.phase, RuntimeGraphPhase.active);
    expect(dependencies.offlineDirectory!.available, isTrue);
    expect(
      dependencies.offlineDownloads!.connectionState,
      OfflineConnectionState.ready,
    );
    expect(audioCreations, 1);
    expect(mediaCreations, 1);
    await expectMaintenanceReleased();
    await expectOfflineOwned();
    expectNoSourceWork();
    await process.close();
    expect(engines.single.disposeCalls, 1);
    final released = await OfflineDirectoryLease.acquire(offline);
    await released.release();
    expectNoSourceWork();
  });
}
