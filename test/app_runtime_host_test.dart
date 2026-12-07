import 'dart:async';
import 'dart:io';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:tuneberth/app/app_dependencies.dart';
import 'package:tuneberth/app/app_process_services.dart';
import 'package:tuneberth/app/app_runtime_host.dart';
import 'package:tuneberth/core/platform/desktop_instance.dart';
import 'package:tuneberth/core/storage/music_database.dart';
import 'package:tuneberth/core/auth/auth_session.dart';
import 'package:tuneberth/core/auth/token_store.dart';
import 'package:tuneberth/core/network/open115_client.dart';
import 'package:tuneberth/core/network/open115_gateway.dart';
import 'package:tuneberth/features/library/data/local_library_scanner.dart';
import 'package:tuneberth/features/library/data/local_metadata_reader.dart';
import 'package:tuneberth/features/library/data/tuneberth_library_repository.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/library/presentation/library_controller.dart';
import 'package:tuneberth/features/playback/data/media_kit_playback_engine.dart';
import 'package:tuneberth/features/playback/domain/playback_engine.dart';
import 'package:tuneberth/features/playback/domain/system_media_session.dart';
import 'package:tuneberth/features/playback/presentation/playback_coordinator.dart';

final class _Session implements SystemMediaSession {
  int closes = 0;
  final metadata = <MusicTrack?>[];
  SystemMediaControls? controls;
  bool failClear = false;
  @override
  void bindControls(SystemMediaControls value) => controls = value;
  @override
  Future<void> updateMetadata(MusicTrack? track) async {
    if (track == null && failClear) throw StateError('Unconfirmed media clear');
    metadata.add(track);
  }

  @override
  Future<void> updateQueueMetadata(List<MusicTrack> tracks, int index) async {}
  @override
  Future<void> updatePlaybackState(
    PlaybackState state, {
    bool canGoNext = false,
    bool canGoPrevious = false,
  }) async {}
  @override
  Future<void> dispose() async => closes++;
}

final class _Engine extends NoopPlaybackEngine {
  final enteredDispose = Completer<void>();
  final releaseDispose = Completer<void>();
  int closes = 0;
  int playCalls = 0;
  bool failFirst = false;
  @override
  Future<void> play() async {
    playCalls++;
    await super.play();
  }

  @override
  Future<void> dispose() async {
    closes++;
    if (!enteredDispose.isCompleted) enteredDispose.complete();
    await releaseDispose.future;
    if (failFirst) {
      failFirst = false;
      throw StateError('Native audio retirement is unconfirmed');
    }
    await super.dispose();
  }
}

final class _CancelFailureEngine extends NoopPlaybackEngine {
  final updates = StreamController<PlaybackState>(
    onCancel: () => Future<void>.error(
      StateError('Native stream cancellation unconfirmed'),
    ),
  );
  int closes = 0;
  @override
  Stream<PlaybackState> get states => updates.stream;
  @override
  Future<void> dispose() async {
    closes++;
    await updates.close();
    await super.dispose();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'two graph generations share one native session until process close',
    () async {
      final actual = _Session();
      var factories = 0;
      final process = AppProcessServices(
        createMediaSession: () async {
          factories++;
          return actual;
        },
      );
      final first = AppDependencies.createInMemory(
        mediaSession: await process.acquireMediaSession(),
      );
      await first.dispose();
      expect(actual.closes, 0);
      final second = AppDependencies.createInMemory(
        mediaSession: await process.acquireMediaSession(),
      );
      expect(factories, 1);
      await second.dispose();
      expect(actual.closes, 0);
      await process.close();
      await process.close();
      expect(actual.closes, 1);
    },
  );

  test(
    'shutdown stays cold when no graph requested optional native services',
    () async {
      var creations = 0;
      final process = AppProcessServices(
        createMediaSession: () async {
          creations++;
          return _Session();
        },
      );
      await process.close();
      expect(creations, 0);
      await expectLater(process.acquireMediaSession(), throwsStateError);
      expect(process.acquireAndroidAudioOpen, throwsStateError);
    },
  );

  test('close waits for already accepted session initialization and revokes its lease', () async {
    final creating = Completer<SystemMediaSession>();
    final actual = _Session();
    final process = AppProcessServices(
      createMediaSession: () => creating.future,
    );
    final acquisition = process.acquireMediaSession();
    final rejected = expectLater(acquisition, throwsStateError);
    var closed = false;
    final closing = process.close().then((_) => closed = true);
    await Future<void>.delayed(Duration.zero);
    expect(closed, isFalse);
    creating.complete(actual);
    await rejected;
    await closing;
    expect(actual.closes, 1);
  });

  test(
    'close during graph startup drains the exact graph before process services',
    () async {
      final actual = _Session();
      final process = AppProcessServices(
        createMediaSession: () async => actual,
      );
      final engine = _Engine();
      final factoryEntered = Completer<void>();
      final releaseFactory = Completer<void>();
      final runtime = AppRuntimeHost(
        process: process,
        createGraph: (services) async {
          final graph = AppDependencies.createInMemory(
            playbackEngine: engine,
            mediaSession: await services.acquireMediaSession(),
          );
          factoryEntered.complete();
          await releaseFactory.future;
          return graph;
        },
      );
      final starting = runtime.start();
      final rejected = expectLater(starting, throwsStateError);
      await factoryEntered.future;
      final closing = runtime.close();
      releaseFactory.complete();
      await engine.enteredDispose.future;
      expect(actual.closes, 0);
      expect(() => runtime.current, throwsStateError);
      engine.releaseDispose.complete();
      await rejected;
      await closing;
      expect(actual.closes, 1);
    },
  );

  test('unconfirmed graph retirement retains process owner and retries exact native cleanup', () async {
    final actual = _Session();
    final process = AppProcessServices(createMediaSession: () async => actual);
    final engine = _Engine()..failFirst = true;
    engine.releaseDispose.complete();
    final runtime = AppRuntimeHost(
      process: process,
      createGraph: (services) async => AppDependencies.createInMemory(
        playbackEngine: engine,
        mediaSession: await services.acquireMediaSession(),
      ),
    );
    await runtime.start();
    await expectLater(runtime.close(), throwsStateError);
    expect(actual.closes, 0);
    await expectLater(runtime.openExternalFiles(const []), throwsStateError);
    await runtime.close();
    expect(engine.closes, 2);
    expect(actual.closes, 1);
  });

  test('startup file paths are consumed once before forwarded files and an empty activation', () async {
    final directory = await Directory.systemTemp.createTemp(
      'tuneberth-host-files-',
    );
    final initial = await File('${directory.path}/initial.wav')
        .writeAsBytes([0]);
    final forwarded = await File('${directory.path}/forwarded.wav')
        .writeAsBytes([1]);
    final process = AppProcessServices(
      createMediaSession: () async => _Session(),
    );
    var activations = 0;
    final ready = Completer<void>();
    final database = await MusicDatabase.openInMemory();
    final engine = _Engine();
    engine.releaseDispose.complete();
    final runtime = AppRuntimeHost(
      process: process,
      initialAudioPaths: [initial.path],
      activateWindow: () async => activations++,
      createGraph: (_) async {
        await ready.future;
        return AppDependencies.createInMemory(
          database: database,
          playbackEngine: engine,
        );
      },
    );
    addTearDown(() async {
      await runtime.close();
      await directory.delete(recursive: true);
    });
    final forward = runtime.openExternalFiles([forwarded.path]);
    final starting = runtime.start();
    ready.complete();
    await starting;
    await forward;
    expect(
      runtime.current.playbackCoordinator.queue.single.filePath,
      p.normalize(forwarded.path),
    );
    await runtime.openExternalFiles(const []);
    expect(
      runtime.current.playbackCoordinator.queue.single.filePath,
      p.normalize(forwarded.path),
    );
    expect(activations, 2);
    expect(engine.playCalls, 2);
    expect(await database.getAllTracks(), hasLength(2));
  });

  test('graph factory synchronous reentry to close cannot escape the startup drain', () async {
    final process = AppProcessServices(
      createMediaSession: () async => _Session(),
    );
    final engine = _Engine();
    Future<void>? closing;
    late AppRuntimeHost runtime;
    runtime = AppRuntimeHost(
      process: process,
      createGraph: (_) async {
        closing = runtime.close();
        return AppDependencies.createInMemory(playbackEngine: engine);
      },
    );
    await expectLater(runtime.start(), throwsStateError);
    await engine.enteredDispose.future;
    var finished = false;
    unawaited(closing!.then((_) => finished = true));
    await Future<void>.delayed(Duration.zero);
    expect(finished, isFalse);
    engine.releaseDispose.complete();
    await closing;
    expect(engine.closes, 1);
  });

  test(
    'optional lease clear failure still permits exact final process disposal',
    () async {
      final actual = _Session();
      final process = AppProcessServices(
        createMediaSession: () async => actual,
      );
      final runtime = AppRuntimeHost(
        process: process,
        createGraph: (services) async => AppDependencies.createInMemory(
          mediaSession: await services.acquireMediaSession(),
        ),
      );
      await runtime.start();
      final graph = runtime.current;
      actual.failClear = true;
      await expectLater(runtime.close(), throwsStateError);
      expect(graph.hasReleasedGraphResources, isTrue);
      expect(actual.closes, 1);
      await runtime.close();
      expect(actual.closes, 1);
    },
  );

  test(
    'close drains queued desktop requests accepted by the ready graph',
    () async {
      final process = AppProcessServices(
        createMediaSession: () async => _Session(),
      );
      final engine = _Engine();
      final activationEntered = Completer<void>();
      final activationRelease = Completer<void>();
      var activations = 0;
      final runtime = AppRuntimeHost(
        process: process,
        createGraph: (_) async =>
            AppDependencies.createInMemory(playbackEngine: engine),
        activateWindow: () async {
          activations++;
          if (activations == 1) {
            activationEntered.complete();
            await activationRelease.future;
          }
        },
      );
      await runtime.start();
      final first = runtime.openExternalFiles(const []);
      final second = runtime.openExternalFiles(const []);
      await activationEntered.future;
      final closing = runtime.close();
      await expectLater(runtime.openExternalFiles(const []), throwsStateError);
      expect(engine.closes, 0);
      activationRelease.complete();
      await Future.wait([first, second]);
      await engine.enteredDispose.future;
      expect(activations, 2);
      engine.releaseDispose.complete();
      await closing;
    },
  );

  test(
    'coordinator retries only its final optional media lease retirement',
    () async {
      final actual = _Session();
      final process = AppProcessServices(
        createMediaSession: () async => actual,
      );
      final graph = AppDependencies.createInMemory(
        mediaSession: await process.acquireMediaSession(),
      );
      actual.failClear = true;
      await expectLater(graph.playbackCoordinator.close(), throwsStateError);
      await expectLater(process.acquireMediaSession(), throwsStateError);
      actual.failClear = false;
      await graph.playbackCoordinator.close();
      await graph.dispose();
      final next = await process.acquireMediaSession();
      await next.dispose();
      await process.close();
      expect(actual.closes, 1);
    },
  );

  test('failed native event drain cannot be mistaken for an optional media failure', () async {
    final engine = _CancelFailureEngine();
    final database = await MusicDatabase.openInMemory();
    final client = Open115Client();
    final account = AuthSession(
      tokenStore: InMemoryTokenStore(),
      client: client,
    );
    final gateway = Open115Gateway(authSession: account, client: client);
    final repository = TuneberthLibraryRepository(
      database: database,
      cloudGateway: gateway,
      localScanner: LocalLibraryScanner(metadataReader: LocalMetadataReader()),
    );
    final library = LibraryController(
      authSession: account,
      repository: repository,
    );
    final playback = PlaybackCoordinator(
      engine: engine,
      cloudGateway: gateway,
      repository: repository,
    );
    var ownerCloses = 0;
    final graph = AppDependencies(
      preferences: null,
      playbackEngine: engine,
      database: database,
      open115Client: client,
      authSession: account,
      open115Gateway: gateway,
      libraryRepository: repository,
      libraryController: library,
      playbackCoordinator: playback,
      closeOwnerConnection: () async => ownerCloses++,
    );
    addTearDown(() async {
      // This intentionally unconfirmed cancellation keeps its failure fence.
      // The harness owns and explicitly releases its test-only resources.
      await library.close();
      await engine.dispose();
      gateway.dispose();
      account.dispose();
      client.dispose();
      await database.close();
    });
    await expectLater(graph.dispose(), throwsStateError);
    expect(graph.playbackCoordinator.hasDrainedNonMediaOperations, isFalse);
    expect(graph.hasReleasedGraphResources, isFalse);
    expect(engine.closes, 0);
    expect(ownerCloses, 0);
    expect(await database.getAllTracks(), isEmpty);
    await expectLater(graph.dispose(), throwsStateError);
    expect(engine.closes, 0);
  });

  test('desktop IPC owner survives graph retirement and retains lock on native failure', () async {
    // Real loopback IPC and a real OS lock belong to the process, independent
    // of graph-local system-media leases and failed native-player shutdown.
    final directory = await Directory.systemTemp.createTemp(
      'tuneberth-runtime-ipc-',
    );
    final previousOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
    final owner = (await DesktopInstance.start(
      directory: directory,
      paths: [],
    ))!;
    final actual = _Session();
    final process = AppProcessServices(
      desktopInstance: owner,
      createMediaSession: () async => actual,
    );
    final retired = AppDependencies.createInMemory(
      mediaSession: await process.acquireMediaSession(),
    );
    await retired.dispose();
    final engine = _Engine()..failFirst = true;
    engine.releaseDispose.complete();
    var activations = 0;
    final runtime = AppRuntimeHost(
      process: process,
      activateWindow: () async => activations++,
      createGraph: (services) async => AppDependencies.createInMemory(
        playbackEngine: engine,
        mediaSession: await services.acquireMediaSession(),
      ),
    );
    addTearDown(() async {
      await runtime.close();
      HttpOverrides.global = previousOverrides;
      await directory.delete(recursive: true);
    });
    final endpointBefore = await File(
      '${directory.path}/${DesktopInstance.metadataName}',
    ).readAsString();
    final endpoint = jsonDecode(endpointBefore) as Map<String, dynamic>;
    final forwarded = _probeDesktop(directory);
    await runtime.start();
    expect((await forwarded)['event'], 'forwarded');
    expect(activations, 1);
    expect(
      await File('${directory.path}/${DesktopInstance.metadataName}')
          .readAsString(),
      endpointBefore,
    );
    await expectLater(runtime.close(), throwsStateError);
    expect(actual.closes, 0);
    // The endpoint is withdrawn while the OS election lock remains owned.
    expect(
      await _probeDesktop(directory),
      containsPair('type', 'DesktopInstanceException'),
    );
    await runtime.close();
    expect(actual.closes, 1);
    final replacement = (await DesktopInstance.start(
      directory: directory,
      paths: [],
    ))!;
    expect(
      (jsonDecode(
        await File('${directory.path}/${DesktopInstance.metadataName}')
            .readAsString(),
      ) as Map)['token'],
      isNot(endpoint['token']),
    );
    await replacement.close();
  });
}

Future<Map<String, dynamic>> _probeDesktop(Directory directory) async {
  var sdkDirectory = File(Platform.resolvedExecutable).parent;
  final executable = Platform.isWindows ? 'dart.exe' : 'dart';
  File? dart;
  for (var depth = 0; depth < 7; depth++) {
    final candidate = File(
      p.join(sdkDirectory.path, 'dart-sdk', 'bin', executable),
    );
    if (candidate.existsSync()) {
      dart = candidate;
      break;
    }
    sdkDirectory = sdkDirectory.parent;
  }
  if (dart == null) throw StateError('Dart SDK not found');
  final child = await Process.start(dart.path, [
    '--disable-dart-dev',
    '--packages=${p.absolute('.dart_tool/package_config.json')}',
    p.absolute('test/support/desktop_instance_process.dart'),
    directory.path,
    'forward',
    '[]',
  ]);
  final output = child.stdout.transform(utf8.decoder).join();
  final errors = child.stderr.transform(utf8.decoder).join();
  try {
    expect(
      await child.exitCode.timeout(const Duration(seconds: 10)),
      0,
      reason: await errors,
    );
    return (jsonDecode((await output).trim()) as Map).cast<String, dynamic>();
  } finally {
    child.kill();
    await child.stdin.close();
    await child.exitCode;
    await output;
    await errors;
  }
}
