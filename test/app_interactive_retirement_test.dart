import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
// Observe real durable writes instead of only checking a persistence flag.
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:tuneberth/app/app_dependencies.dart';
import 'package:tuneberth/core/storage/app_preferences.dart';
import 'package:tuneberth/core/storage/music_database.dart';
import 'package:tuneberth/features/library/data/android_audio_open.dart';
import 'package:tuneberth/features/library/data/android_saf_library.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/playback/data/media_kit_playback_engine.dart';
import 'package:tuneberth/features/playback/domain/crossfade_control.dart';
import 'package:tuneberth/features/playback/domain/equalizer_settings.dart';
import 'package:tuneberth/features/playback/domain/replay_gain_settings.dart';
import 'package:tuneberth/features/playback/domain/playback_transition.dart';

const _track = MusicTrack(
  id: 'local:saf:retirement',
  sourceId: 'content://retirement/document/selected',
  sourceType: MusicSourceType.local,
  title: 'Accepted before retirement',
  filePath: 'content://retirement/document/selected',
  extension: 'flac',
);

final class _Gate {
  final entered = Completer<void>();
  final release = Completer<void>();
  Future<void> hold() {
    if (!entered.isCompleted) entered.complete();
    return release.future;
  }

  void open() {
    if (!release.isCompleted) release.complete();
  }
}

final class _Store extends InMemorySharedPreferencesStore {
  _Store() : super.empty();
  final writes = <String>[];
  _Gate? themeGate;
  _Gate? writeGate;
  String? delayedKey;
  @override
  Future<bool> setValue(String type, String key, Object value) async {
    writes.add(key);
    if (key.endsWith('theme_mode')) await themeGate?.hold();
    if (delayedKey != null && key.endsWith(delayedKey!)) {
      await writeGate?.hold();
    }
    return super.setValue(type, key, value);
  }
}

final class _Inbox extends AndroidAudioOpen {
  final requestsController =
      StreamController<AndroidAudioOpenRequest>.broadcast(sync: true);
  final acknowledged = <String>[];
  int disposals = 0;
  @override
  Stream<AndroidAudioOpenRequest> get requests => requestsController.stream;
  @override
  Future<void> initialize() async {}
  @override
  Future<void> acknowledge(String id) async => acknowledged.add(id);
  @override
  Future<void> dispose() async {
    disposals++;
    await requestsController.close();
    await super.dispose();
  }

  void send(String id) => requestsController.add(
    AndroidAudioOpenRequest(
      id: id,
      action: 'android.intent.action.VIEW',
      uris: [Uri.parse(_track.filePath)],
      persistedUris: {Uri.parse(_track.filePath)},
      recovered: false,
    ),
  );
}

final class _Documents extends AndroidSafLibrary {
  final gate = _Gate();
  int reads = 0;
  @override
  Future<AndroidSafOpenedDocument> readDocument(Uri uri) async {
    reads++;
    await gate.hold();
    return AndroidSafOpenedDocument(
      uri: uri,
      track: _track,
      persistedRead: true,
      seekable: true,
    );
  }

  @override
  Future<void> dispose() async {}
}

final class _Engine extends NoopPlaybackEngine
    implements CrossfadeControl, SuccessorPlaybackControl {
  int plays = 0;
  int pauses = 0;
  int disposals = 0;
  _Gate? crossfadeGate;
  final crossfadeApplied = <CrossfadeSettings>[];
  void Function()? onCancellation;
  @override
  SuccessorCapability get successorCapability =>
      SuccessorCapability.unsupported;
  @override
  PlaybackOccurrence? get currentOccurrence => null;
  @override
  Stream<PlaybackTransition> get transitions => const Stream.empty();
  @override
  Future<PreparedSuccessor> prepareNext(SuccessorPlan plan) =>
      Future.error(StateError('Not available in this fixture'));
  @override
  Future<void> cancelPreparedNext([Object? token]) async =>
      onCancellation?.call();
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
    await super.dispose();
  }

  @override
  CrossfadeSettings crossfadeSettings = const CrossfadeSettings();
  @override
  CrossfadeCapability get crossfadeCapability =>
      const CrossfadeCapability(available: true);
  @override
  Duration get successorPreparationLeadTime => const Duration(seconds: 5);
  @override
  Stream<OutgoingPlaybackEnded> get outgoingPlaybackEnded =>
      const Stream.empty();
  @override
  Future<void> finishOutgoingPlayback() async {}
  @override
  Future<void> setCrossfadeSettings(CrossfadeSettings settings) async {
    await crossfadeGate?.hold();
    crossfadeSettings = settings;
    crossfadeApplied.add(settings);
  }
}

final class _EqualizerBackend implements AudioEqualizerBackend {
  final gate = _Gate();
  int calls = 0;
  @override
  Future<void> apply(EqualizerSettings settings) async {
    calls++;
    await gate.hold();
  }
}

final class _ReplayGainBackend implements AudioReplayGainBackend {
  final gate = _Gate();
  int calls = 0;
  @override
  Future<void> apply(ReplayGainSettings settings) async {
    calls++;
    await gate.hold();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _Store store;
  late AppPreferences writer;
  late MusicDatabase database;
  late _Engine engine;
  late AppDependencies graph;
  _Documents? documents;
  _EqualizerBackend? equalizerBackend;
  _ReplayGainBackend? replayGainBackend;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    store = _Store();
    SharedPreferencesStorePlatform.instance = store;
    writer = AppPreferences.fromSharedPreferences(
      await SharedPreferences.getInstance(),
    );
    database = await MusicDatabase.openInMemory();
    engine = _Engine();
    documents = null;
    equalizerBackend = null;
    replayGainBackend = null;
    graph = AppDependencies.createInMemory(
      preferences: writer,
      database: database,
      playbackEngine: engine,
    );
  });

  tearDown(() async {
    store.themeGate?.open();
    store.writeGate?.open();
    equalizerBackend?.gate.open();
    replayGainBackend?.gate.open();
    engine.crossfadeGate?.open();
    documents?.gate.open();
    await graph.dispose();
  });

  test(
    'accepted SAF producer imports, plays and ACKs before final pause',
    () async {
      await graph.dispose();
      database = await MusicDatabase.openInMemory();
      engine = _Engine();
      documents = _Documents();
      final inbox = _Inbox();
      graph = AppDependencies.createInMemory(
        preferences: writer,
        database: database,
        playbackEngine: engine,
        safLibrary: documents,
        audioFilesAndroidOpen: inbox,
      );
      await graph.audioFiles.initialize();
      inbox.send('accepted');
      await documents!.gate.entered.future;
      graph.beginInteractiveRetirement();
      inbox.send('after-retirement');
      final draining = graph.drainInteractiveForRetirement();
      var drained = false;
      unawaited(draining.then((_) => drained = true));
      await Future<void>.delayed(Duration.zero);
      expect(drained, isFalse);
      expect(inbox.acknowledged, isEmpty);
      expect(engine.disposals, 0);
      await expectLater(
        graph.preferences!.setThemeMode(ThemeMode.light),
        throwsStateError,
      );
      documents!.gate.open();
      await draining;
      expect((await database.getAllTracks()).map((t) => t.id), [_track.id]);
      expect(inbox.acknowledged, ['accepted']);
      expect(documents!.reads, 1);
      expect(engine.plays, 1);
      expect(engine.pauses, 1);
      expect(engine.disposals, 0);
      expect(inbox.disposals, 0);
      expect(graph.playbackCoordinator.isPlaying, isFalse);
      expect((await writer.exportSnapshot()).playbackSession!.queueIds, [
        _track.id,
      ]);
      await graph.dispose();
      expect(engine.disposals, 1);
      expect(inbox.disposals, 1);
    },
  );

  test('queued crossfade handoff retains authority after retirement', () async {
    await graph.crossfade!.initialize();
    final gate = engine.crossfadeGate = _Gate();
    const first = CrossfadeSettings(
      enabled: true,
      duration: Duration(seconds: 3),
    );
    const finalValue = CrossfadeSettings(
      enabled: true,
      duration: Duration(seconds: 7),
    );
    final applying = graph.crossfade!.update(first);
    await gate.entered.future;
    final queued = graph.crossfade!.update(finalValue);
    graph.beginInteractiveRetirement();
    final draining = graph.drainInteractiveForRetirement();
    var drained = false;
    unawaited(draining.then((_) => drained = true));
    await graph.crossfade!.update(const CrossfadeSettings());
    await Future<void>.delayed(Duration.zero);
    expect(drained, isFalse);
    gate.open();
    await Future.wait([applying, queued, draining]);
    expect(engine.crossfadeSettings, finalValue);
    expect((await writer.exportSnapshot()).crossfade, finalValue);
    expect(engine.disposals, 0);
    expect(graph.crossfade!.errorMessage, isNull);
  });

  test(
    'accepted UI preference ACK drains but stale view cannot write',
    () async {
      final target = await writer.exportSnapshot();
      final gate = store.themeGate = _Gate();
      final writing = graph.preferences!.setThemeMode(ThemeMode.light);
      await gate.entered.future;
      graph.beginInteractiveRetirement();
      final draining = graph.drainInteractiveForRetirement();
      var drained = false;
      unawaited(draining.then((_) => drained = true));
      await expectLater(
        graph.preferences!.setThemeMode(ThemeMode.dark),
        throwsStateError,
      );
      await expectLater(
        graph.preferences!.setLyricOffset(
          'local:stale',
          const Duration(seconds: 1),
        ),
        throwsStateError,
      );
      await expectLater(
        graph.preferences!.setOpen115Root(cid: '2', name: 'stale'),
        throwsStateError,
      );
      await expectLater(
        graph.preferences!.applySnapshot(target),
        throwsStateError,
      );
      await Future<void>.delayed(Duration.zero);
      expect(drained, isFalse);
      gate.open();
      await Future.wait([writing, draining]);
      expect((await writer.exportSnapshot()).themeMode, ThemeMode.light);
      expect(
        store.writes.where((key) => key.endsWith('theme_mode')),
        hasLength(1),
      );
    },
  );

  for (final kind in ['equalizer', 'replay_gain']) {
    test(
      '$kind busy listener retirement drains actual native and preference ACKs',
      () async {
        await graph.dispose();
        database = await MusicDatabase.openInMemory();
        engine = _Engine();
        equalizerBackend = _EqualizerBackend();
        replayGainBackend = _ReplayGainBackend();
        graph = AppDependencies.createInMemory(
          preferences: writer,
          database: database,
          playbackEngine: engine,
          equalizerBackend: equalizerBackend,
          replayGainBackend: replayGainBackend,
        );
        final Listenable controller = kind == 'equalizer'
            ? graph.equalizer!
            : graph.replayGain!;
        final native = kind == 'equalizer'
            ? equalizerBackend!.gate
            : replayGainBackend!.gate;
        final persisted = store.writeGate = _Gate();
        store.delayedKey = kind;
        Future<void>? draining;
        controller.addListener(() {
          draining ??= graph.drainInteractiveForRetirement();
        });
        final updating = kind == 'equalizer'
            ? graph.equalizer!.update(EqualizerSettings(enabled: true))
            : graph.replayGain!.update(
                ReplayGainSettings(mode: ReplayGainMode.track),
              );
        await native.entered.future;
        expect(draining, isNotNull);
        var drained = false;
        unawaited(draining!.then((_) => drained = true));
        await Future<void>.delayed(Duration.zero);
        expect(drained, isFalse);
        native.open();
        await persisted.entered.future;
        await Future<void>.delayed(Duration.zero);
        expect(drained, isFalse);
        persisted.open();
        await Future.wait([updating, draining!]);
        final snapshot = await writer.exportSnapshot();
        if (kind == 'equalizer') {
          expect(snapshot.equalizer.enabled, isTrue);
          expect(equalizerBackend!.calls, 1);
        } else {
          expect(snapshot.replayGain.mode, ReplayGainMode.track);
          expect(replayGainBackend!.calls, 1);
        }
      },
    );
  }

  test(
    'native successor cancellation cannot reenter open DSP admission',
    () async {
      await graph.dispose();
      database = await MusicDatabase.openInMemory();
      engine = _Engine();
      equalizerBackend = _EqualizerBackend();
      equalizerBackend!.gate.open();
      graph = AppDependencies.createInMemory(
        preferences: writer,
        database: database,
        playbackEngine: engine,
        equalizerBackend: equalizerBackend,
      );
      var callbacks = 0;
      engine.onCancellation = () {
        callbacks++;
        unawaited(graph.equalizer!.update(EqualizerSettings(enabled: true)));
      };
      graph.beginInteractiveRetirement();
      expect(callbacks, greaterThan(0));
      await graph.drainInteractiveForRetirement();
      expect(equalizerBackend!.calls, 0);
      expect(store.writes.where((key) => key.endsWith('equalizer')), isEmpty);
      engine.onCancellation = null;
    },
  );
}
