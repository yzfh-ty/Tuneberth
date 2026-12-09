import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tuneberth/app/app_dependencies.dart';
import 'package:tuneberth/app/app_graph_environment.dart';
import 'package:tuneberth/app/app_process_services.dart';
import 'package:tuneberth/app/app_runtime_host.dart';
import 'package:tuneberth/core/storage/app_preferences.dart';
import 'package:tuneberth/core/storage/music_database.dart';
import 'package:tuneberth/core/storage/music_database_restore.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/playback/data/media_kit_playback_engine.dart';
import 'package:tuneberth/features/playback/domain/playback_engine.dart';
import 'package:tuneberth/features/playback/domain/system_media_session.dart';

final class _Engine extends NoopPlaybackEngine {
  final enteredDispose = Completer<void>();
  Completer<void>? disposeGate;
  bool failSettings = false;
  int plays = 0;
  int disposals = 0;
  @override
  Future<void> play() async {
    plays++;
    await super.play();
  }

  @override
  Future<void> setVolume(double value) async {
    if (failSettings) throw StateError('Unconfirmed candidate settings');
    await super.setVolume(value);
  }

  @override
  Future<void> dispose() async {
    disposals++;
    if (!enteredDispose.isCompleted) enteredDispose.complete();
    await disposeGate?.future;
    await super.dispose();
  }
}

final class _Media implements SystemMediaSession {
  int disposals = 0;
  bool failQueue = false;
  @override
  void bindControls(SystemMediaControls controls) {}
  @override
  Future<void> updateMetadata(MusicTrack? track) async {}
  @override
  Future<void> updateQueueMetadata(List<MusicTrack> tracks, int index) async {
    if (tracks.isNotEmpty && failQueue) {
      throw StateError('Unconfirmed candidate media publication');
    }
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
  late Directory directory;
  late MusicDatabase observer;
  late AppPreferences preferences;
  late AppRuntimeHost host;
  late _Engine oldEngine;
  late _Media media;
  late List<_Engine> candidates;
  var failCandidate = false;
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    preferences = await AppPreferences.load();
    directory = await Directory.systemTemp.createTemp('device-storage-host-');
    observer = await MusicDatabase.open(
      customPath: '${directory.path}/library.db',
    );
    final file = await File('${directory.path}/fixture.flac').writeAsBytes([1]);
    final track = MusicTrack(
      id: 'local:fixture',
      sourceId: 'fixture',
      sourceType: MusicSourceType.local,
      title: 'Fixture',
      filePath: file.path,
      extension: 'flac',
    );
    await observer.upsertTracks([track]);
    media = _Media();
    oldEngine = _Engine();
    candidates = [];
    failCandidate = false;
    final process = AppProcessServices(createMediaSession: () async => media);
    host = AppRuntimeHost(
      process: process,
      createGraph: (services) async => AppDependencies.createInMemory(
        database: await MusicDatabase.open(
          customPath: '${directory.path}/library.db',
        ),
        preferences: preferences,
        playbackEngine: oldEngine,
        mediaSession: await services.acquireMediaSession(),
      ),
      environment: AppGraphEnvironment(
        loadPreferences: () async => preferences,
        openDatabase: () =>
            MusicDatabase.open(customPath: '${directory.path}/library.db'),
        supportDirectory: () async => Directory('${directory.path}/support'),
        createAudio: (_) async {
          final engine = _Engine()..failSettings = failCandidate;
          candidates.add(engine);
          return AppGraphAudio(engine: engine);
        },
      ),
    );
    await host.start();
    await host.current.libraryController.initialize();
    await host.current.playbackCoordinator.playTrack(track);
  });
  tearDown(() async {
    media.failQueue = false;
    for (final engine in candidates) {
      engine.failSettings = false;
    }
    final gate = oldEngine.disposeGate;
    if (gate != null && !gate.isCompleted) gate.complete();
    await host.close();
    await observer.close();
    await directory.delete(recursive: true);
  });

  test('storage action waits for complete old graph retirement and publishes paused current data', () async {
    final old = host.current;
    oldEngine.disposeGate = Completer<void>();
    var actions = 0;
    final switching = host.applyDeviceStorage((lease) async {
      actions++;
      expect(old.hasReleasedGraphResources, isTrue);
      expect((await observer.getBackupRestoreMaintenance()).activeLease, lease);
    });
    await oldEngine.enteredDispose.future;
    expect(actions, 0);
    expect(host.isReady, isFalse);
    expect(media.disposals, 0);
    oldEngine.disposeGate!.complete();
    final graph = await switching;
    expect(actions, 1);
    expect(graph, isNot(same(old)));
    expect(host.isReady, isTrue);
    expect(candidates.single.plays, 0);
    expect(
      graph.playbackCoordinator.state.status,
      isNot(PlaybackStatus.playing),
    );
    expect((await observer.getBackupRestoreMaintenance()).blocked, isFalse);
    expect(media.disposals, 0);
  });

  test('failed storage action retries with the exact held lease and keeps process session', () async {
    final leases = <BackupRestoreMaintenanceLease>[];
    await expectLater(
      host.applyDeviceStorage((lease) async {
        leases.add(lease);
        if (leases.length == 1) throw StateError('Unconfirmed migration');
      }),
      throwsStateError,
    );
    expect(host.phase, AppRuntimePhase.deviceStorageFailed);
    expect(host.hasPendingDeviceStorage, isTrue);
    expect(host.isReady, isFalse);
    expect(
      (await observer.getBackupRestoreMaintenance()).activeLease,
      leases.single,
    );
    expect(media.disposals, 0);
    await host.retryDeviceStorage();
    expect(leases, hasLength(2));
    expect(leases[1], leases[0]);
    expect(oldEngine.disposals, 1);
    expect(candidates.single.plays, 0);
    expect(host.hasPendingDeviceStorage, isFalse);
  });

  test(
    'candidate activation retry does not reapply a committed storage action',
    () async {
      media.failQueue = true;
      var actions = 0;
      await expectLater(
        host.applyDeviceStorage((_) async => actions++),
        throwsStateError,
      );
      expect(actions, 1);
      expect(candidates, hasLength(1));
      media.failQueue = false;
      await host.retryDeviceStorage();
      expect(actions, 1);
      expect(candidates, hasLength(1));
      expect(candidates.single.plays, 0);
      expect(host.isReady, isTrue);
    },
  );

  test(
    'close drains an accepted storage action and releases its exact held lease',
    () async {
      final entered = Completer<void>();
      final resume = Completer<void>();
      BackupRestoreMaintenanceLease? held;
      final applying = host.applyDeviceStorage((lease) async {
        held = lease;
        entered.complete();
        await resume.future;
      });
      await entered.future;
      final rejected = expectLater(applying, throwsStateError);
      var closed = false;
      final closing = host.close().then((_) => closed = true);
      await Future<void>.delayed(Duration.zero);
      expect(closed, isFalse);
      expect((await observer.getBackupRestoreMaintenance()).activeLease, held);
      expect(media.disposals, 0);
      resume.complete();
      await rejected;
      await closing;
      expect(candidates, isEmpty);
      expect((await observer.getBackupRestoreMaintenance()).blocked, isFalse);
      expect(media.disposals, 1);
    },
  );
}
