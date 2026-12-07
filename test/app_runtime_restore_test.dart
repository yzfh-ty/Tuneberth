import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tuneberth/app/app_dependencies.dart';
import 'package:tuneberth/app/app_graph_environment.dart';
import 'package:tuneberth/app/app_process_services.dart';
import 'package:tuneberth/app/app_runtime_host.dart';
import 'package:tuneberth/core/backup/backup_archive.dart';
import 'package:tuneberth/core/backup/backup_restore_identity.dart';
import 'package:tuneberth/core/network/cloud115_gateway.dart';
import 'package:tuneberth/core/platform/desktop_instance.dart';
import 'package:tuneberth/core/storage/app_preferences.dart';
import 'package:tuneberth/core/storage/music_database.dart';
import 'package:tuneberth/core/storage/music_database_snapshot.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/playback/data/media_kit_playback_engine.dart';
import 'package:tuneberth/features/playback/domain/playback_engine.dart';
import 'package:tuneberth/features/playback/domain/playback_session_snapshot.dart';
import 'package:tuneberth/features/playback/domain/playback_source.dart';
import 'package:tuneberth/features/playback/domain/system_media_session.dart';

const _libraryId = '0123456789abcdef0123456789abcdef';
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

final class _Gate {
  final entered = Completer<void>();
  final _released = Completer<void>();

  Future<void> hold() {
    if (!entered.isCompleted) entered.complete();
    return _released.future;
  }

  void release() {
    if (!_released.isCompleted) _released.complete();
  }
}

final class _Engine extends NoopPlaybackEngine {
  int playCalls = 0;
  int disposals = 0;
  bool failSettings = false;
  String? loadedId;
  final playedIds = <String?>[];

  @override
  Future<void> load(
    PlaybackSource source, {
    Duration position = Duration.zero,
  }) async {
    loadedId = source.trackId;
    await super.load(source, position: position);
  }

  @override
  Future<void> play() async {
    playCalls++;
    playedIds.add(loadedId);
    await super.play();
  }

  @override
  Future<void> setVolume(double volume) async {
    if (failSettings) throw StateError('Unconfirmed native volume');
    await super.setVolume(volume);
  }

  @override
  Future<void> dispose() async {
    disposals++;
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
      throw StateError('Unconfirmed system media queue');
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

final class _Gateway implements Cloud115Gateway {
  @override
  int get sessionEpoch => 0;
  @override
  void registerKnownTrack(MusicTrack track) {}
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Unexpected cloud work ${invocation.memberName}');
}

/// Every generation opens the same actual SQLite file. The observer never
/// participates in graph ownership, so it can prove which writes survived a
/// retirement, cancellation, failed candidate or committed restore.
final class _Fixture {
  late Directory directory;
  late String databasePath;
  late MusicDatabase observer;
  late AppPreferences preferences;
  late Uint8List archiveBytes;
  late AppGraphEnvironment environment;
  final media = _Media();
  final firstEngine = _Engine();
  final replacementEngines = <_Engine>[];
  final connections = <MusicDatabase>[];
  final gates = <_Gate>[];
  AppRuntimeHost? runtime;
  AppProcessServices? process;
  bool failNextAudioSettings = false;
  bool failNextPreferenceLoad = false;

  Future<void> initialize() async {
    SharedPreferences.setMockInitialValues({});
    preferences = await AppPreferences.load();
    await preferences.setVolume(0.25);
    await preferences.setPlaybackSession(
      PlaybackSessionSnapshot(
        queueIds: [_incoming.id],
        currentIndex: 0,
        position: const Duration(milliseconds: 1234),
      ),
    );
    final archive = BackupArchive(
      sourceLibraryId: _libraryId,
      createdAtMillis: 1,
      database: MusicDatabaseBackupSnapshot(
        catalogRevision: 1,
        localRevision: 0,
        tracks: const [BackupTrackRecord(track: _incoming, updatedAtMillis: 1)],
        favorites: const [],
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
    archiveBytes = const BackupArchiveCodec().encode(archive);
    await preferences.setVolume(0.8);
    await preferences.setPlaybackSession(null);
    directory = await Directory.systemTemp.createTemp(
      'tuneberth-host-restore-',
    );
    databasePath = p.join(directory.path, 'library.db');
    observer = await MusicDatabase.open(customPath: databasePath);
    await observer.upsertTracks([_existing]);
    environment = AppGraphEnvironment(
      loadPreferences: () async {
        if (failNextPreferenceLoad) {
          failNextPreferenceLoad = false;
          throw StateError('Preference store temporarily unavailable');
        }
        return preferences;
      },
      openDatabase: openConnection,
      supportDirectory: () async =>
          Directory(p.join(directory.path, 'support')),
      decorateGateway: (_) => _Gateway(),
      createAudio: (_) async {
        final engine = _Engine()..failSettings = failNextAudioSettings;
        failNextAudioSettings = false;
        replacementEngines.add(engine);
        return AppGraphAudio(engine: engine);
      },
    );
  }

  Future<MusicDatabase> openConnection() async {
    final connection = await MusicDatabase.open(customPath: databasePath);
    connections.add(connection);
    return connection;
  }

  Future<AppDependencies> createInitialGraph(
    AppProcessServices services,
  ) async {
    final graph = AppDependencies.createInMemory(
      preferences: preferences,
      database: await openConnection(),
      playbackEngine: firstEngine,
      mediaSession: await services.acquireMediaSession(),
    );
    await graph.libraryController.initialize();
    return graph;
  }

  AppRuntimeHost createHost({
    Future<void> Function()? activateWindow,
    AppGraphFactory? createGraph,
    DesktopInstance? desktopInstance,
  }) {
    final services = AppProcessServices(
      desktopInstance: desktopInstance,
      createMediaSession: () async => media,
    );
    process = services;
    return runtime = AppRuntimeHost(
      process: services,
      environment: environment,
      createGraph: createGraph ?? createInitialGraph,
      activateWindow: activateWindow,
    );
  }

  _Gate gate() {
    final result = _Gate();
    gates.add(result);
    return result;
  }

  Future<File> audioFile(String name) =>
      File(p.join(directory.path, name)).writeAsBytes([0]);

  Future<void> close() async {
    media.failQueue = false;
    for (final gate in gates) {
      gate.release();
    }
    await runtime?.close();
    await process?.close();
    for (final connection in connections) {
      await connection.close();
    }
    await observer.close();
    await directory.delete(recursive: true);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _Fixture fixture;

  setUp(() async {
    fixture = _Fixture();
    await fixture.initialize();
  });

  tearDown(() async => fixture.close());

  for (final confirm in [false, true]) {
    test(
      '${confirm ? 'confirmation' : 'cancellation'} drains assigned old work and routes restoration arrivals to the replacement',
      () async {
        final focus = fixture.gate();
        var activations = 0;
        final host = fixture.createHost(
          activateWindow: () async {
            if (++activations == 1) await focus.hold();
          },
        );
        expect(host.generation, 0);
        await host.start();
        final old = host.current;
        expect(host.generation, 1);
        final acceptedFile = await fixture.audioFile('before-restore.wav');
        final laterFile = await fixture.audioFile('during-restore.wav');
        final accepted = host.openExternalFiles([acceptedFile.path]);
        await focus.entered.future;

        final preparing = host.prepareRestore(fixture.archiveBytes);
        // This must be a synchronous fence, before retirement can reach any
        // asynchronous player, preference, database or native acknowledgment.
        expect(host.isReady, isFalse);
        expect(host.phase.name, 'preparingRestore');
        expect(host.hasPendingRestore, isTrue);
        expect(() => host.current, throwsStateError);
        await expectLater(
          old.audioFiles.openPaths([laterFile.path]),
          throwsStateError,
        );
        await expectLater(old.playbackCoordinator.play(), throwsStateError);
        expect(fixture.firstEngine.disposals, 0);

        final later = host.openExternalFiles([laterFile.path]);
        var laterHandled = false;
        unawaited(
          later.then((_) => laterHandled = true, onError: (Object _) {}),
        );
        await Future<void>.delayed(Duration.zero);
        expect(laterHandled, isFalse);
        expect(activations, 1);

        focus.release();
        await accepted;
        await preparing.timeout(const Duration(seconds: 5));
        expect(host.phase.name, 'awaitingRestoreConfirmation');
        expect(host.canCancelRestore, isTrue);
        expect(host.restorePreview, isNotNull);
        expect(host.generation, 1);
        expect(fixture.firstEngine.playCalls, 1);
        expect(fixture.firstEngine.disposals, 1);
        expect(fixture.media.disposals, 0);
        expect(laterHandled, isFalse);
        expect(
          (await fixture.observer.getAllTracks()).map(
            (track) => track.filePath,
          ),
          contains(p.normalize(acceptedFile.path)),
        );
        expect(
          (await fixture.observer.getAllTracks()).map(
            (track) => track.filePath,
          ),
          isNot(contains(p.normalize(laterFile.path))),
        );

        await (confirm ? host.confirmRestore() : host.cancelRestore());
        await later;
        expect(host.phase.name, 'ready');
        expect(host.isReady, isTrue);
        expect(host.hasPendingRestore, isFalse);
        expect(host.generation, 2);
        expect(identical(host.current, old), isFalse);
        expect(
          host.current.playbackCoordinator.queue.single.filePath,
          p.normalize(laterFile.path),
        );
        expect(fixture.replacementEngines.single.playCalls, 1);
        expect(activations, 2);
        final ids = (await fixture.observer.getAllTracks()).map(
          (track) => track.id,
        );
        expect(
          ids.contains(backupRestoredTrackId(_libraryId, _incoming.id)),
          confirm,
        );
        expect(fixture.preferences.volume, confirm ? 0.25 : 0.8);
      },
    );
  }

  test(
    'closing fails next-generation waiters before draining the process inbox',
    () async {
      final host = fixture.createHost();
      await host.start();
      await host.prepareRestore(fixture.archiveBytes);
      final pending = host.openExternalFiles(const []);
      final rejected = expectLater(pending, throwsStateError);
      await host.close().timeout(const Duration(seconds: 5));
      await rejected;
      expect(host.phase.name, 'closed');
      expect(host.isReady, isFalse);
      expect(fixture.replacementEngines, isEmpty);
      expect(fixture.media.disposals, 1);
      expect(
        (await fixture.observer.getBackupRestoreMaintenance()).blocked,
        isFalse,
      );
    },
  );

  test('restoration holds at most 32 external requests and drains them after cancellation', () async {
    var activations = 0;
    final host = fixture.createHost(activateWindow: () async => activations++);
    await host.start();
    await host.prepareRestore(fixture.archiveBytes);
    final pending = List.generate(32, (_) => host.openExternalFiles(const []));
    await expectLater(host.openExternalFiles(const []), throwsStateError);
    expect(activations, 0);
    expect(host.generation, 1);
    await host.cancelRestore();
    await Future.wait(pending);
    expect(activations, 32);
    expect(host.generation, 2);
    expect(fixture.replacementEngines.single.playCalls, 0);
    // Finishing the admitted batch restores capacity for an ordinary request.
    await host.openExternalFiles(const []);
    expect(activations, 33);
  });

  test(
    'restore during startup is rejected without replacing the startup gate',
    () async {
      final factory = fixture.gate();
      final host = fixture.createHost(
        createGraph: (services) async {
          await factory.hold();
          return fixture.createInitialGraph(services);
        },
      );
      final starting = host.start();
      await factory.entered.future;
      final startupOpen = host.openExternalFiles(const []);
      expect(host.phase.name, 'starting');
      await expectLater(
        host.prepareRestore(fixture.archiveBytes),
        throwsStateError,
      );
      expect(host.hasPendingRestore, isFalse);
      expect(host.generation, 0);
      factory.release();
      await starting;
      await startupOpen;
      expect(host.isReady, isTrue);
      expect(host.generation, 1);
      expect(fixture.firstEngine.disposals, 0);
    },
  );

  test(
    'invalid backup bytes leave the active graph and its generation usable',
    () async {
      final host = fixture.createHost();
      await host.start();
      final before = host.current;
      await expectLater(
        host.prepareRestore(Uint8List.fromList([0])),
        throwsA(isA<BackupArchiveException>()),
      );
      expect(host.isReady, isTrue);
      expect(host.phase.name, 'ready');
      expect(host.hasPendingRestore, isFalse);
      expect(host.generation, 1);
      expect(identical(host.current, before), isTrue);
      expect(fixture.firstEngine.disposals, 0);
      await host.openExternalFiles(const []);
    },
  );

  test('failed replacement keeps arrivals pending until retry publishes one usable generation', () async {
    final host = fixture.createHost();
    await host.start();
    await host.prepareRestore(fixture.archiveBytes);
    final file = await fixture.audioFile('waiting-for-retry.wav');
    final pending = host.openExternalFiles([file.path]);
    var handled = false;
    unawaited(pending.then((_) => handled = true, onError: (Object _) {}));
    fixture.failNextAudioSettings = true;
    await expectLater(host.confirmRestore(), throwsStateError);
    expect(host.phase.name, 'restoreFailed');
    expect(host.restoreFailure, isNotNull);
    expect(host.isReady, isFalse);
    expect(host.canCancelRestore, isFalse);
    expect(host.generation, 1);
    expect(handled, isFalse);
    await expectLater(host.cancelRestore(), throwsStateError);
    expect(host.phase.name, 'restoreFailed');
    await host.retryRestore();
    await pending;
    expect(host.phase.name, 'ready');
    expect(host.generation, 2);
    expect(
      host.current.playbackCoordinator.queue.single.filePath,
      p.normalize(file.path),
    );
    expect(fixture.replacementEngines, hasLength(2));
    expect(fixture.replacementEngines.first.disposals, 1);
    expect(fixture.replacementEngines.last.playCalls, 1);
    final snapshot = await fixture.observer.getBackupSnapshot();
    expect(
      snapshot.tracks.where(
        (record) =>
            record.track.id == backupRestoredTrackId(_libraryId, _incoming.id),
      ),
      hasLength(1),
    );
    expect(
      snapshot.history
          .singleWhere(
            (record) =>
                record.trackId ==
                backupRestoredTrackId(_libraryId, _incoming.id),
          )
          .playCount,
      3,
    );
  });

  test('rejected confirmation before preview does not replace the preparation retry command', () async {
    final host = fixture.createHost();
    await host.start();
    fixture.failNextPreferenceLoad = true;
    await expectLater(
      host.prepareRestore(fixture.archiveBytes),
      throwsStateError,
    );
    expect(host.phase.name, 'restoreFailed');
    expect(host.restorePreview, isNull);
    final pending = host.openExternalFiles(const []);
    await expectLater(host.confirmRestore(), throwsStateError);
    await host.retryRestore();
    expect(host.phase.name, 'awaitingRestoreConfirmation');
    expect(host.restorePreview, isNotNull);
    expect(host.generation, 1);
    expect(fixture.replacementEngines, isEmpty);
    await host.cancelRestore();
    await pending;
    expect(host.generation, 2);
  });

  test('rejected cancellation after a lost media acknowledgement preserves retry of the same candidate', () async {
    final host = fixture.createHost();
    await host.start();
    await host.prepareRestore(fixture.archiveBytes);
    final pending = host.openExternalFiles(const []);
    fixture.media.failQueue = true;
    await expectLater(host.confirmRestore(), throwsStateError);
    expect(host.phase.name, 'restoreFailed');
    expect(host.canCancelRestore, isFalse);
    expect(fixture.replacementEngines, hasLength(1));
    final engine = fixture.replacementEngines.single;
    expect(engine.disposals, 0);
    await expectLater(host.cancelRestore(), throwsStateError);
    fixture.media.failQueue = false;
    await host.retryRestore();
    await pending;
    expect(host.isReady, isTrue);
    expect(host.generation, 2);
    expect(fixture.replacementEngines, [same(engine)]);
    expect(engine.disposals, 0);
    expect(engine.playCalls, 0);
    expect(
      host.current.playbackCoordinator.queue.single.id,
      backupRestoredTrackId(_libraryId, _incoming.id),
    );
    expect(
      (await fixture.observer.getBackupSnapshot()).history.single.playCount,
      3,
    );
  });

  test('a startup assignment listener appends a reentrant request after all earlier waiters', () async {
    final factory = fixture.gate();
    final firstFile = await fixture.audioFile('startup-A.wav');
    final reentrantFile = await fixture.audioFile('reentrant-B.wav');
    final secondFile = await fixture.audioFile('startup-C.wav');
    Future<void>? reentrant;
    var reentered = false;
    late AppRuntimeHost host;
    host = fixture.createHost(
      createGraph: (services) async {
        await factory.hold();
        final graph = await fixture.createInitialGraph(services);
        graph.audioFiles.addListener(() {
          if (graph.audioFiles.isOpening && !reentered) {
            reentered = true;
            reentrant = host.openExternalFiles([reentrantFile.path]);
          }
        });
        return graph;
      },
    );
    final starting = host.start();
    await factory.entered.future;
    final first = host.openExternalFiles([firstFile.path]);
    final second = host.openExternalFiles([secondFile.path]);
    factory.release();
    await starting;
    expect(reentrant, isNotNull);
    await Future.wait([first, second, reentrant!])
        .timeout(const Duration(seconds: 5));
    final byPath = {
      for (final track in await fixture.observer.getAllTracks())
        track.filePath: track.id,
    };
    expect(fixture.firstEngine.playedIds, [
      byPath[p.normalize(firstFile.path)],
      byPath[p.normalize(secondFile.path)],
      byPath[p.normalize(reentrantFile.path)],
    ]);
    expect(
      host.current.playbackCoordinator.queue.single.filePath,
      p.normalize(reentrantFile.path),
    );
    expect(host.generation, 1);
  });

  test('ready listener restore retains every request admitted before startup publication', () async {
    final factory = fixture.gate();
    final focus = fixture.gate();
    var activations = 0;
    final host = fixture.createHost(
      createGraph: (services) async {
        await factory.hold();
        return fixture.createInitialGraph(services);
      },
      activateWindow: () async {
        if (++activations == 1) await focus.hold();
      },
    );
    Future<Object>? preparing;
    host.addListener(() {
      if (host.isReady && host.generation == 1 && preparing == null) {
        preparing = host.prepareRestore(fixture.archiveBytes);
      }
    });
    final firstFile = await fixture.audioFile('first-startup-forward.wav');
    final secondFile = await fixture.audioFile('second-startup-forward.wav');
    final starting = host.start();
    await factory.entered.future;
    final first = host.openExternalFiles([firstFile.path]);
    final second = host.openExternalFiles([secondFile.path]);
    factory.release();
    await starting;
    await focus.entered.future;
    expect(preparing, isNotNull);
    expect(host.phase.name, 'preparingRestore');
    expect(host.isReady, isFalse);
    expect(fixture.firstEngine.disposals, 0);
    focus.release();
    await Future.wait([first, second]).timeout(const Duration(seconds: 5));
    await preparing!.timeout(const Duration(seconds: 5));
    expect(fixture.firstEngine.playCalls, 2);
    expect(fixture.firstEngine.disposals, 1);
    final paths = (await fixture.observer.getAllTracks()).map(
      (track) => track.filePath,
    );
    expect(
      paths,
      containsAll([p.normalize(firstFile.path), p.normalize(secondFile.path)]),
    );
    expect(fixture.replacementEngines, isEmpty);
    await host.cancelRestore();
    expect(host.generation, 2);
  });

  test('audio busy notification can synchronously begin restore without losing the accepted request', () async {
    final host = fixture.createHost();
    await host.start();
    final old = host.current;
    final file = await fixture.audioFile('reentrant-restore.wav');
    Future<Object>? preparing;
    void listener() {
      if (old.audioFiles.isOpening && preparing == null) {
        preparing = host.prepareRestore(fixture.archiveBytes);
      }
    }

    old.audioFiles.addListener(listener);
    final accepted = host.openExternalFiles([file.path]);
    expect(preparing, isNotNull);
    expect(host.isReady, isFalse);
    await accepted.timeout(const Duration(seconds: 5));
    await preparing!.timeout(const Duration(seconds: 5));
    expect(fixture.firstEngine.playCalls, 1);
    expect(fixture.firstEngine.disposals, 1);
    expect(
      (await fixture.observer.getAllTracks()).map((track) => track.filePath),
      contains(p.normalize(file.path)),
    );
    await host.cancelRestore();
    expect(host.generation, 2);
  });

  test('desktop endpoint survives restore and acknowledges only replacement handling', () async {
    final previousOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = previousOverrides);
    final instanceDirectory = await Directory(
      p.join(fixture.directory.path, 'instance'),
    ).create();
    final owner = (await DesktopInstance.start(
      directory: instanceDirectory,
      paths: [],
    ))!;
    final focus = fixture.gate();
    final host = fixture.createHost(
      desktopInstance: owner,
      activateWindow: focus.hold,
    );
    await host.start();
    final endpointFile = File(
      p.join(instanceDirectory.path, DesktopInstance.metadataName),
    );
    final before = await endpointFile.readAsString();
    final endpoint = (jsonDecode(before) as Map).cast<String, dynamic>();
    await host.prepareRestore(fixture.archiveBytes);
    expect(await endpointFile.readAsString(), before);
    final file = await fixture.audioFile('desktop-during-restore.wav');
    final response = _post(endpoint, [file.path]);
    var acknowledged = false;
    unawaited(
      response.then((_) => acknowledged = true, onError: (Object _) {}),
    );
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(acknowledged, isFalse);
    final cancelling = host.cancelRestore();
    await cancelling;
    await focus.entered.future.timeout(const Duration(seconds: 5));
    expect(acknowledged, isFalse);
    expect(fixture.replacementEngines.single.playCalls, 0);
    expect(await endpointFile.readAsString(), before);
    focus.release();
    expect(await response.timeout(const Duration(seconds: 5)), HttpStatus.ok);
    expect(fixture.replacementEngines.single.playCalls, 1);
    expect(
      host.current.playbackCoordinator.queue.single.filePath,
      p.normalize(file.path),
    );
    expect(await endpointFile.readAsString(), before);
    await host.close();
    expect(await endpointFile.exists(), isFalse);
  });
}

Future<int> _post(Map<String, dynamic> endpoint, List<String> paths) async {
  final client = HttpClient()..findProxy = (_) => 'DIRECT';
  try {
    final request = await client.postUrl(
      Uri.http('127.0.0.1:${endpoint['port']}', '/v1/open'),
    );
    request.headers
      ..set(HttpHeaders.authorizationHeader, 'Bearer ${endpoint['token']}')
      ..contentType = ContentType.json;
    request.write(jsonEncode({'version': 1, 'id': 'a' * 32, 'paths': paths}));
    final response = await request.close();
    await response.drain<void>();
    return response.statusCode;
  } finally {
    client.close(force: true);
  }
}
