import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';
// Test the real optimistic platform cache and its durable acknowledgement.
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:tuneberth/app/app_dependencies.dart';
import 'package:tuneberth/app/app_graph_environment.dart';
import 'package:tuneberth/app/app_process_services.dart';
import 'package:tuneberth/app/app_runtime_host.dart';
import 'package:tuneberth/app/desktop_shell_controller.dart';
import 'package:tuneberth/core/platform/desktop_instance.dart';
import 'package:tuneberth/core/platform/desktop_tray.dart';
import 'package:tuneberth/core/platform/desktop_window.dart';
import 'package:tuneberth/core/storage/app_preferences.dart';
import 'package:tuneberth/core/storage/music_database.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/playback/data/media_kit_playback_engine.dart';
import 'package:tuneberth/features/playback/domain/playback_engine.dart';
import 'package:tuneberth/features/playback/domain/playback_source.dart';
import 'package:tuneberth/features/playback/domain/system_media_session.dart';

const shellFirstTrack = MusicTrack(
  id: 'local:shell-first',
  sourceId: 'shell-first',
  sourceType: MusicSourceType.local,
  title: 'First song',
  filePath: '/music/shell-first.wav',
  extension: 'wav',
  duration: Duration(minutes: 3),
);
const shellSecondTrack = MusicTrack(
  id: 'local:shell-second',
  sourceId: 'shell-second',
  sourceType: MusicSourceType.local,
  title: 'Second song',
  filePath: '/music/shell-second.wav',
  extension: 'wav',
  duration: Duration(minutes: 4),
);

class ShellPreferenceStore extends InMemorySharedPreferencesStore {
  ShellPreferenceStore() : super.empty();
  Future<bool?> Function(String key, Object value)? onWrite;
  final writes = <String>[];

  @override
  Future<bool> setValue(String valueType, String key, Object value) async {
    writes.add(key);
    final result = await onWrite?.call(key, value);
    if (result == false) return false;
    return super.setValue(valueType, key, value);
  }
}

class ShellEngine extends NoopPlaybackEngine {
  int disposals = 0;
  int plays = 0;
  int pauses = 0;
  int loads = 0;
  int disposalFailures = 0;
  Completer<void>? disposeGate;
  final disposeEntered = Completer<void>();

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
  Future<void> pause() async {
    pauses++;
    await super.pause();
  }

  @override
  Future<void> dispose() async {
    disposals++;
    if (!disposeEntered.isCompleted) disposeEntered.complete();
    await disposeGate?.future;
    if (disposalFailures > 0) {
      disposalFailures--;
      throw StateError('Native audio retirement is unconfirmed');
    }
    await super.dispose();
  }
}

class ShellMediaSession implements SystemMediaSession {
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

class ShellTray implements DesktopTray {
  final actionEvents = StreamController<DesktopTrayAction>.broadcast(
    sync: true,
  );
  final availabilityEvents = StreamController<bool>.broadcast(sync: true);
  final menus = <DesktopTrayMenu>[];
  bool _available = false;
  bool _closed = false;
  int initializations = 0;
  int closes = 0;
  int initializationFailures = 0;
  int menuFailures = 0;
  Completer<void>? initializeGate;
  Completer<void>? updateGate;
  Completer<void>? closeGate;
  @override
  bool get available => _available;
  @override
  Stream<bool> get availability => availabilityEvents.stream;
  @override
  Stream<DesktopTrayAction> get actions => actionEvents.stream;

  void setAvailable(bool value) {
    _available = value;
    availabilityEvents.add(value);
  }

  @override
  Future<void> initialize() async {
    initializations++;
    await initializeGate?.future;
    if (initializationFailures > 0) {
      initializationFailures--;
      throw StateError('Tray host not connected');
    }
    setAvailable(true);
  }

  @override
  Future<void> update(DesktopTrayMenu menu) async {
    menus.add(menu);
    await updateGate?.future;
    if (menuFailures > 0) {
      menuFailures--;
      throw StateError('Menu publication not confirmed');
    }
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    closes++;
    await closeGate?.future;
    _closed = true;
    setAvailable(false);
  }

  Future<void> disposeStreams() async {
    await actionEvents.close();
    await availabilityEvents.close();
  }
}

class ShellWindowBridge {
  ShellWindowBridge() {
    channel = MethodChannel('test/desktop-shell/${_sequence++}');
    window = DesktopWindow(channel: channel);
    binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
      call,
    ) async {
      calls.add(call.method);
      switch (call.method) {
        case 'hide':
          visible = false;
          await hideGate?.future;
        case 'activate':
          await activateGate?.future;
          visible = true;
        case 'requestClose':
          // Native posting acknowledges first; the eventual window decision
          // still arrives through DesktopWindow's registered method handler.
          final operation = Future<void>.microtask(() async {
            try {
              await fromNative();
            } catch (error) {
              postedErrors.add(error);
            }
          });
          postedRequests.add(operation);
        default:
          throw MissingPluginException('Unexpected desktop window method');
      }
      return null;
    });
  }

  static int _sequence = 0;
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  late final MethodChannel channel;
  late final DesktopWindow window;
  final calls = <String>[];
  final decisions = <String>[];
  final postedRequests = <Future<void>>[];
  final postedErrors = <Object>[];
  bool visible = true;
  bool destroyed = false;
  Completer<void>? hideGate;
  Completer<void>? activateGate;

  Future<String> fromNative() async {
    const codec = StandardMethodCodec();
    final reply = Completer<ByteData?>();
    await binding.defaultBinaryMessenger.handlePlatformMessage(
      channel.name,
      codec.encodeMethodCall(const MethodCall('requestClose')),
      reply.complete,
    );
    final encoded = await reply.future;
    final value = codec.decodeEnvelope(encoded!) as String;
    decisions.add(value);
    if (value == 'exit') destroyed = true;
    // A hide decision does not hide again: the real runner relies on the
    // window visibility that Dart already confirmed, including its fallback.
    return value;
  }

  Future<void> drainPostedRequests() async {
    await Future.wait(postedRequests);
  }

  void dispose() {
    channel.setMethodCallHandler(null);
    binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
  }
}

class DesktopShellFixture {
  static Future<DesktopShellFixture> create({
    bool startRuntime = true,
    bool initializeTray = true,
    bool restoreable = false,
    Future<void>? graphGate,
  }) async {
    final fixture = DesktopShellFixture._();
    SharedPreferences.setMockInitialValues({});
    fixture.store = ShellPreferenceStore();
    SharedPreferencesStorePlatform.instance = fixture.store;
    fixture.preferences = await AppPreferences.load();
    fixture.directory = await Directory.systemTemp.createTemp(
      'tuneberth-shell-',
    );
    final firstFile = await File('${fixture.directory.path}/first.wav')
        .writeAsBytes([1]);
    final secondFile = await File('${fixture.directory.path}/second.wav')
        .writeAsBytes([2]);
    fixture.tracks = [
      shellFirstTrack.copyWith(filePath: firstFile.path),
      shellSecondTrack.copyWith(filePath: secondFile.path),
    ];
    if (restoreable) {
      FlutterSecureStorage.setMockInitialValues({});
      fixture.databasePath = '${fixture.directory.path}/library.db';
      fixture.firstDatabase = await MusicDatabase.open(
        customPath: fixture.databasePath,
      );
      await fixture.firstDatabase!.upsertTracks(fixture.tracks);
    }
    final instanceDirectory = await Directory(
      '${fixture.directory.path}/instance',
    ).create();
    fixture.instance = (await DesktopInstance.start(
      directory: instanceDirectory,
      paths: const [],
    ))!;
    fixture.process = AppProcessServices(
      desktopInstance: fixture.instance,
      createMediaSession: () async => fixture.media,
    );
    fixture.runtime = AppRuntimeHost(
      process: fixture.process,
      environment: restoreable
          ? AppGraphEnvironment(
              loadPreferences: () async => fixture.preferences,
              openDatabase: () =>
                  MusicDatabase.open(customPath: fixture.databasePath),
              supportDirectory: () async =>
                  Directory('${fixture.directory.path}/support'),
              createAudio: (_) async {
                final engine = ShellEngine();
                fixture.replacementEngines.add(engine);
                return AppGraphAudio(engine: engine);
              },
            )
          : const AppGraphEnvironment(),
      createGraph: (services) async {
        fixture.graph = AppDependencies.createInMemory(
          preferences: fixture.preferences,
          database: fixture.firstDatabase,
          playbackEngine: fixture.engine,
          mediaSession: await services.acquireMediaSession(),
        );
        if (restoreable) {
          await fixture.graph.libraryController.initialize();
        } else {
          fixture.graph.libraryController.seedTracksForTesting(fixture.tracks);
        }
        await graphGate;
        return fixture.graph;
      },
    );
    fixture.shell = DesktopShellController(
      runtime: fixture.runtime,
      window: fixture.bridge.window,
      tray: fixture.tray,
      preferences: fixture.preferences,
    );
    fixture.bridge.window.setWindowCloseHandler(
      fixture.shell.handleWindowClose,
    );
    if (startRuntime) await fixture.runtime.start();
    if (initializeTray) await fixture.shell.initialize();
    return fixture;
  }

  DesktopShellFixture._();
  late final Directory directory;
  late final ShellPreferenceStore store;
  late final AppPreferences preferences;
  late final DesktopInstance instance;
  late final AppProcessServices process;
  late final AppRuntimeHost runtime;
  late final AppDependencies graph;
  late final DesktopShellController shell;
  late final List<MusicTrack> tracks;
  String? databasePath;
  MusicDatabase? firstDatabase;
  final replacementEngines = <ShellEngine>[];
  final engine = ShellEngine();
  final media = ShellMediaSession();
  final tray = ShellTray();
  final bridge = ShellWindowBridge();
  File get endpoint => File('${instance.directory.path}/endpoint.json');

  Future<void> play() => graph.playbackCoordinator.playQueue(tracks);

  Future<void> close() async {
    for (final gate in [
      tray.initializeGate,
      tray.updateGate,
      tray.closeGate,
      bridge.hideGate,
      bridge.activateGate,
      engine.disposeGate,
    ]) {
      if (gate != null && !gate.isCompleted) gate.complete();
    }
    engine.disposalFailures = 0;
    await shell.close();
    await bridge.drainPostedRequests();
    shell.dispose();
    bridge.dispose();
    await tray.disposeStreams();
    await directory.delete(recursive: true);
  }
}

Future<void> settleShell() async {
  for (var i = 0; i < 8; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}
