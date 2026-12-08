import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:desktop_drop/desktop_drop.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tuneberth/app/app.dart';
import 'package:tuneberth/app/app_dependencies.dart';
import 'package:tuneberth/app/app_graph_environment.dart';
import 'package:tuneberth/app/app_process_services.dart';
import 'package:tuneberth/app/app_runtime_host.dart';
import 'package:tuneberth/app/app_shell.dart';
import 'package:tuneberth/core/auth/auth_session.dart';
import 'package:tuneberth/core/auth/token_store.dart';
import 'package:tuneberth/core/backup/backup_archive.dart';
import 'package:tuneberth/core/backup/backup_restore_identity.dart';
import 'package:tuneberth/core/network/cloud115_gateway.dart';
import 'package:tuneberth/core/network/open115_client.dart';
import 'package:tuneberth/core/storage/app_preferences.dart';
import 'package:tuneberth/core/storage/music_database.dart';
import 'package:tuneberth/core/storage/music_database_snapshot.dart';
import 'package:tuneberth/features/library/data/local_library_scanner.dart';
import 'package:tuneberth/features/library/data/local_metadata_reader.dart';
import 'package:tuneberth/features/library/data/tuneberth_library_repository.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/library/presentation/library_controller.dart';
import 'package:tuneberth/features/playback/data/media_kit_playback_engine.dart';
import 'package:tuneberth/features/playback/domain/playback_engine.dart';
import 'package:tuneberth/features/playback/domain/playback_session_snapshot.dart';
import 'package:tuneberth/features/playback/domain/playback_source.dart';
import 'package:tuneberth/features/playback/domain/system_media_session.dart';
import 'package:tuneberth/features/playback/presentation/playback_coordinator.dart';
import 'package:tuneberth/features/settings/presentation/backup_restore_page.dart';

const _sourceLibrary = '0123456789abcdef0123456789abcdef';
const _existing = MusicTrack(
  id: 'local:binding-existing',
  sourceId: 'binding-existing',
  sourceType: MusicSourceType.local,
  title: 'Current library song',
  filePath: '/never-open/current-song.flac',
  extension: 'flac',
);
const _incoming = MusicTrack(
  id: 'local:binding-incoming',
  sourceId: 'binding-incoming',
  sourceType: MusicSourceType.local,
  title: 'Restored library song',
  filePath: '/never-trust/restored-song.flac',
  extension: 'flac',
);

final class _Engine extends NoopPlaybackEngine {
  int loads = 0;
  int plays = 0;
  int disposals = 0;

  @override
  Future<void> load(
    PlaybackSource source, {
    Duration position = Duration.zero,
  }) async {
    loads++;
    await super.load(source, position: position);
  }

  @override
  Future<void> play() async {
    plays++;
    await super.play();
  }

  @override
  Future<void> dispose() async {
    disposals++;
    await super.dispose();
  }
}

final class _Media implements SystemMediaSession {
  int disposals = 0;

  @override
  void bindControls(SystemMediaControls controls) {}
  @override
  Future<void> updateMetadata(MusicTrack? track) async {}
  @override
  Future<void> updateQueueMetadata(List<MusicTrack> tracks, int index) async {}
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

final class _CountingPlayback extends PlaybackCoordinator {
  _CountingPlayback({
    required super.engine,
    required Cloud115Gateway gateway,
    required TuneberthLibraryRepository repository,
    required AppPreferences preferences,
    required super.mediaSession,
  }) : super(
         cloudGateway: gateway,
         repository: repository,
         preferences: preferences,
       );

  int flushRequests = 0;

  @override
  Future<void> flushSession({bool requireConfirmation = false}) {
    flushRequests++;
    return super.flushSession(requireConfirmation: requireConfirmation);
  }
}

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

final class _BindingFixture {
  late Directory directory;
  late String databasePath;
  late AppPreferences preferences;
  late MusicDatabase observer;
  late Uint8List archiveBytes;
  late AppGraphEnvironment environment;
  late AppRuntimeHost runtime;
  late AppProcessServices process;
  late _CountingPlayback firstPlayback;
  final firstEngine = _Engine();
  final media = _Media();
  final replacementEngines = <_Engine>[];
  final connections = <MusicDatabase>[];
  final gates = <_Gate>[];

  Future<void> initialize() async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    preferences = await AppPreferences.load();
    await preferences.setThemeMode(ThemeMode.light);
    await preferences.setPlaybackSession(
      PlaybackSessionSnapshot(
        queueIds: [_incoming.id],
        currentIndex: 0,
        position: const Duration(milliseconds: 4321),
      ),
    );
    archiveBytes = const BackupArchiveCodec().encode(
      BackupArchive(
        sourceLibraryId: _sourceLibrary,
        createdAtMillis: 1700000000000,
        database: MusicDatabaseBackupSnapshot(
          catalogRevision: 1,
          localRevision: 0,
          tracks: const [
            BackupTrackRecord(track: _incoming, updatedAtMillis: 1),
          ],
          favorites: const [],
          playlists: const [],
          playlistItems: const [],
          history: const [],
          localRoots: const [],
          reservedIdentityIds: const {},
        ),
        preferences: await preferences.exportSnapshot(),
      ),
    );
    await preferences.setThemeMode(ThemeMode.dark);
    await preferences.setPlaybackSession(null);
    directory = await Directory.systemTemp.createTemp(
      'tuneberth-root-binding-',
    );
    databasePath = p.join(directory.path, 'library.db');
    observer = await MusicDatabase.open(customPath: databasePath);
    await observer.upsertTracks([_existing]);
    environment = AppGraphEnvironment(
      loadPreferences: () async => preferences,
      openDatabase: _openConnection,
      supportDirectory: () async =>
          Directory(p.join(directory.path, 'support')),
      decorateGateway: (_) => _Gateway(),
      createAudio: (_) async {
        final engine = _Engine();
        replacementEngines.add(engine);
        return AppGraphAudio(engine: engine);
      },
    );
  }

  Future<MusicDatabase> _openConnection() async {
    final connection = await MusicDatabase.open(customPath: databasePath);
    connections.add(connection);
    return connection;
  }

  Future<AppDependencies> _createFirstGraph(AppProcessServices services) async {
    final database = await _openConnection();
    final client = Open115Client();
    final account = AuthSession(
      tokenStore: InMemoryTokenStore(),
      client: client,
    );
    final gateway = _Gateway();
    final repository = TuneberthLibraryRepository(
      database: database,
      cloudGateway: gateway,
      localScanner: LocalLibraryScanner(metadataReader: LocalMetadataReader()),
    );
    final library = LibraryController(
      authSession: account,
      repository: repository,
      preferences: preferences,
    );
    firstPlayback = _CountingPlayback(
      engine: firstEngine,
      gateway: gateway,
      repository: repository,
      preferences: preferences,
      mediaSession: await services.acquireMediaSession(),
    );
    final graph = AppDependencies(
      preferences: preferences,
      database: database,
      open115Client: client,
      authSession: account,
      open115Gateway: gateway,
      libraryRepository: repository,
      libraryController: library,
      playbackEngine: firstEngine,
      playbackCoordinator: firstPlayback,
    );
    await library.initialize();
    return graph;
  }

  Future<void> start({
    Future<void> Function()? activateWindow,
    List<String> initialAudioPaths = const [],
  }) async {
    process = AppProcessServices(createMediaSession: () async => media);
    runtime = AppRuntimeHost(
      process: process,
      environment: environment,
      createGraph: _createFirstGraph,
      activateWindow: activateWindow,
      initialAudioPaths: initialAudioPaths,
    );
    await runtime.start();
  }

  _Gate gate() {
    final gate = _Gate();
    gates.add(gate);
    return gate;
  }

  Future<File> audioFile(String name) =>
      File(p.join(directory.path, name)).writeAsBytes([0]);

  Future<void> close() async {
    for (final gate in gates) {
      gate.release();
    }
    await runtime.close();
    await process.close();
    for (final connection in connections) {
      await connection.close();
    }
    await observer.close();
    await directory.delete(recursive: true);
  }
}

final class _UnmountProbe extends StatefulWidget {
  const _UnmountProbe({required this.onDispose});

  final VoidCallback onDispose;

  @override
  State<_UnmountProbe> createState() => _UnmountProbeState();
}

final class _UnmountProbeState extends State<_UnmountProbe> {
  @override
  void dispose() {
    widget.onDispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => const AlertDialog(
    title: Text('旧运行图弹窗'),
    content: Text('此弹窗必须随旧播放器界面卸载。'),
  );
}

Future<void> _showSettings(WidgetTester tester) async {
  await tester.tap(find.byKey(const ValueKey('navigation-settings')));
  await tester.pumpAndSettle();
  await tester.ensureVisible(
    find.byKey(const ValueKey('backup-import-button')),
  );
  await tester.pumpAndSettle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<_BindingFixture> fixture(
    WidgetTester tester, {
    Future<void> Function()? activateWindow,
    bool start = true,
  }) async {
    final value = _BindingFixture();
    await tester.runAsync(() async {
      await value.initialize();
      if (start) await value.start(activateWindow: activateWindow);
    });
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.runAsync(value.close);
    });
    return value;
  }

  testWidgets(
    'runtime retirement unmounts the old shell, root dialog and snackbar before rebuilding a fresh generation',
    (tester) async {
      final value = await fixture(tester);
      final host = value.runtime;
      await tester.pumpWidget(TuneberthApp(runtime: host));
      await tester.pumpAndSettle();
      final firstShell = tester.state(find.byType(AppShell));
      expect(tester.widget<DropTarget>(find.byType(DropTarget)).enable, isTrue);
      await tester.tap(find.byKey(const ValueKey('navigation-favorites')));
      await tester.pumpAndSettle();
      expect(find.text('还没有收藏的歌曲'), findsOneWidget);
      final shellContext = tester.element(find.byType(AppShell));
      ScaffoldMessenger.of(shellContext)
          .showSnackBar(const SnackBar(content: Text('旧运行图消息')));
      var dialogDisposals = 0;
      unawaited(
        showDialog<void>(
          context: shellContext,
          builder: (_) => _UnmountProbe(onDispose: () => dialogDisposals++),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('旧运行图弹窗'), findsOneWidget);

      await tester.runAsync(() => host.prepareRestore(value.archiveBytes));
      await tester.pumpAndSettle();
      expect(find.byType(AppShell), findsNothing);
      expect(find.byType(BackupRestorePage), findsOneWidget);
      expect(
        tester.widget<DropTarget>(find.byType(DropTarget)).enable,
        isFalse,
      );
      expect(find.text('旧运行图弹窗'), findsNothing);
      expect(find.text('旧运行图消息'), findsNothing);
      expect(dialogDisposals, 1);
      expect(value.firstEngine.disposals, 1);
      expect(value.media.disposals, 0);

      await tester.runAsync(host.cancelRestore);
      await tester.pumpAndSettle();
      expect(host.generation, 2);
      expect(tester.widget<DropTarget>(find.byType(DropTarget)).enable, isTrue);
      expect(find.byType(BackupRestorePage), findsNothing);
      expect(find.byType(AppShell), findsOneWidget);
      expect(
        identical(tester.state(find.byType(AppShell)), firstShell),
        isFalse,
      );
      expect(find.text('还没有收藏的歌曲'), findsNothing);
      expect(find.text(_existing.title), findsWidgets);
      expect(value.replacementEngines.single.loads, 0);
      expect(value.replacementEngines.single.plays, 0);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'confirmed generation reads restored theme and paused selection without loading any source',
    (tester) async {
      final value = await fixture(tester);
      final host = value.runtime;
      await tester.pumpWidget(TuneberthApp(runtime: host));
      await tester.pumpAndSettle();
      expect(
        Theme.of(tester.element(find.byType(AppShell))).brightness,
        Brightness.dark,
      );

      await tester.runAsync(() => host.prepareRestore(value.archiveBytes));
      await tester.pumpAndSettle();
      expect(host.generation, 1);
      expect(value.replacementEngines, isEmpty);
      await tester.runAsync(host.confirmRestore);
      await tester.pumpAndSettle();
      final graph = host.current;
      expect(host.generation, 2);
      expect(
        Theme.of(tester.element(find.byType(AppShell))).brightness,
        Brightness.light,
      );
      expect(graph.preferences!.themeMode, ThemeMode.light);
      expect(graph.playbackCoordinator.status, PlaybackStatus.paused);
      expect(
        graph.playbackCoordinator.queue.single.id,
        backupRestoredTrackId(_sourceLibrary, _incoming.id),
      );
      expect(
        graph.playbackCoordinator.position,
        const Duration(milliseconds: 4321),
      );
      expect(value.firstEngine.loads, 0);
      expect(value.firstEngine.plays, 0);
      expect(value.replacementEngines.single.loads, 0);
      expect(value.replacementEngines.single.plays, 0);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'busy runtime lifecycle does not flush the retired controller while an accepted request still drains',
    (tester) async {
      final value = await fixture(tester, start: false);
      final focus = (await tester.runAsync(() async => value.gate()))!;
      await tester.runAsync(() => value.start(activateWindow: focus.hold));
      final host = value.runtime;
      await tester.pumpWidget(TuneberthApp(runtime: host));
      await tester.pumpAndSettle();
      await tester.runAsync(() async {
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.inactive,
        );
        await value.firstPlayback.flushSession();
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
      });
      await tester.pump();
      expect(value.firstPlayback.flushRequests, greaterThan(0));

      late Future<void> external;
      await tester.runAsync(() async {
        external = host.openExternalFiles(const []);
        await focus.entered.future;
      });
      late Future<Object> preparing;
      await tester.runAsync(() async {
        preparing = host.prepareRestore(value.archiveBytes);
      });
      await tester.pump();
      final before = value.firstPlayback.flushRequests;
      expect(host.isReady, isFalse);
      expect(value.firstEngine.disposals, 0);
      for (final state in [
        AppLifecycleState.inactive,
        AppLifecycleState.hidden,
        AppLifecycleState.paused,
        AppLifecycleState.detached,
        AppLifecycleState.resumed,
      ]) {
        tester.binding.handleAppLifecycleStateChanged(state);
        await tester.pump();
      }
      expect(value.firstPlayback.flushRequests, before);
      expect(value.firstEngine.disposals, 0);
      expect(tester.takeException(), isNull);
      await tester.runAsync(() async {
        focus.release();
        await external;
        await preparing;
      });
      await tester.pumpAndSettle();
      await tester.runAsync(host.cancelRestore);
      await tester.pumpAndSettle();
      expect(find.byType(AppShell), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'unmounting an app borrowing a runtime leaves its graph and process usable',
    (tester) async {
      final value = await fixture(tester);
      final host = value.runtime;
      final graph = host.current;
      await tester.pumpWidget(TuneberthApp(runtime: host));
      await tester.pumpAndSettle();
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
      expect(host.isReady, isTrue);
      expect(identical(host.current, graph), isTrue);
      expect(value.firstEngine.disposals, 0);
      expect(value.media.disposals, 0);
      await tester.runAsync(() => host.openExternalFiles(const []));
      expect(host.isReady, isTrue);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'a runtime owns initial files once and a cancellation generation never autoplays them again',
    (tester) async {
      final value = await fixture(tester, start: false);
      final file = (await tester.runAsync(
        () => value.audioFile('startup-only.wav'),
      ))!;
      await tester.runAsync(() => value.start(initialAudioPaths: [file.path]));
      final host = value.runtime;
      expect(value.firstEngine.loads, 1);
      expect(value.firstEngine.plays, 1);
      await tester.pumpWidget(
        TuneberthApp(runtime: host, initialAudioPaths: [file.path]),
      );
      await tester.pumpAndSettle();
      expect(value.firstEngine.loads, 1);
      expect(value.firstEngine.plays, 1);
      await tester.runAsync(() => host.prepareRestore(value.archiveBytes));
      await tester.pumpAndSettle();
      await tester.runAsync(host.cancelRestore);
      await tester.pumpAndSettle();
      expect(host.current.playbackCoordinator.status, PlaybackStatus.paused);
      expect(
        host.current.playbackCoordinator.queue.single.filePath,
        p.normalize(file.path),
      );
      expect(value.firstEngine.loads, 1);
      expect(value.firstEngine.plays, 1);
      expect(value.replacementEngines.single.loads, 0);
      expect(value.replacementEngines.single.plays, 0);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'standalone borrowed dependencies retain ownership after the app unmounts',
    (tester) async {
      final engine = _Engine();
      final dependencies = AppDependencies.createInMemory(
        playbackEngine: engine,
      );
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        var finished = false;
        late Future<void> closing;
        await tester.runAsync(() async {
          closing = dependencies.dispose().whenComplete(() => finished = true);
          closing.ignore();
        });
        // This graph was created in the widget zone. Its stream listeners and
        // completion futures need fake microtasks while close runs in real
        // async; neither clock may be parked behind the other one.
        for (var attempt = 0; attempt < 100 && !finished; attempt++) {
          await tester.pump(const Duration(milliseconds: 10));
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 1)),
          );
        }
        expect(
          finished,
          isTrue,
          reason: 'standalone graph cleanup must settle',
        );
        await tester.runAsync(() => closing);
      });
      await tester.pumpWidget(TuneberthApp(dependencies: dependencies));
      await tester.pumpAndSettle();
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
      expect(engine.disposals, 0);
      expect(dependencies.hasReleasedGraphResources, isFalse);
      await dependencies.playbackCoordinator.flushSession();
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'picker completion from an unmounted old generation cannot begin another restore',
    (tester) async {
      final value = await fixture(tester);
      final host = value.runtime;
      final selection = Completer<Uint8List?>();
      await tester.pumpWidget(
        TuneberthApp(runtime: host, pickBackupArchive: () => selection.future),
      );
      await tester.pumpAndSettle();
      await _showSettings(tester);
      await tester.tap(find.byKey(const ValueKey('backup-import-button')));
      await tester.pump();
      expect(host.isReady, isTrue);

      await tester.runAsync(() => host.prepareRestore(value.archiveBytes));
      await tester.pumpAndSettle();
      await tester.runAsync(host.cancelRestore);
      await tester.pumpAndSettle();
      final replacement = host.current;
      expect(host.generation, 2);
      selection.complete(value.archiveBytes);
      await tester.pumpAndSettle();
      expect(host.isReady, isTrue);
      expect(host.generation, 2);
      expect(identical(host.current, replacement), isTrue);
      expect(value.replacementEngines.single.disposals, 0);
      expect(find.byType(BackupRestorePage), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );
}
