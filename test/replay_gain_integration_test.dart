import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
// Fault injection for the platform acknowledgement of the direct dependency.
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:tuneberth/app/app_dependencies.dart';
import 'package:tuneberth/core/storage/app_preferences.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/playback/data/media_kit_playback_engine.dart';
import 'package:tuneberth/features/playback/domain/playback_engine.dart';
import 'package:tuneberth/features/playback/domain/playback_source.dart';
import 'package:tuneberth/features/playback/domain/replay_gain_settings.dart';

final class _Backend implements AudioReplayGainBackend {
  final applied = <ReplayGainSettings>[];
  Future<void> Function(ReplayGainSettings)? onApply;

  @override
  Future<void> apply(ReplayGainSettings settings) async {
    await onApply?.call(settings);
    applied.add(settings);
  }
}

final class _Engine extends NoopPlaybackEngine {
  bool disposed = false;
  int loads = 0;
  Future<void> Function()? beforePlay;

  @override
  Future<void> load(
    PlaybackSource source, {
    Duration position = Duration.zero,
  }) {
    loads++;
    return super.load(source, position: position);
  }

  @override
  Future<void> play() async {
    await beforePlay?.call();
    await super.play();
  }

  @override
  Future<void> dispose() async {
    disposed = true;
    await super.dispose();
  }
}

final class _FailingStore extends InMemorySharedPreferencesStore {
  _FailingStore() : super.empty();
  bool failWrites = false;

  @override
  Future<bool> setValue(String valueType, String key, Object value) {
    if (failWrites && key.endsWith('tuneberth.playback.replay_gain')) {
      return Future.value(false);
    }
    return super.setValue(valueType, key, value);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('preferences persist and restore device ReplayGain settings', () async {
    final prefs = await AppPreferences.load();
    expect(prefs.replayGain, ReplayGainSettings());
    final value = ReplayGainSettings(
      mode: ReplayGainMode.album,
      preampDb: -2,
      fallbackDb: -3,
      preventClipping: true,
    );
    await prefs.setReplayGain(value);
    final raw = await SharedPreferences.getInstance();
    await raw.reload();
    expect(AppPreferences.fromSharedPreferences(raw).replayGain, value);
    await prefs.setReplayGain(value.copyWith(mode: ReplayGainMode.off));
    final restored = (await AppPreferences.load()).replayGain;
    expect(restored.mode, ReplayGainMode.off);
    expect(restored.preampDb, -2);
    expect(restored.fallbackDb, -3);
  });

  test(
    'wrong storage types and malformed JSON restore disabled defaults',
    () async {
      final raw = await SharedPreferences.getInstance();
      final prefs = AppPreferences.fromSharedPreferences(raw);
      await raw.setInt('tuneberth.playback.replay_gain', 1);
      expect(prefs.replayGain, ReplayGainSettings());
      for (final value in ['invalid', '{}', 'x' * 4097]) {
        await raw.setString('tuneberth.playback.replay_gain', value);
        expect(prefs.replayGain, ReplayGainSettings());
      }
    },
  );

  test(
    'failed platform write does not leave a falsely saved local cache',
    () async {
      final store = _FailingStore();
      SharedPreferencesStorePlatform.instance = store;
      final prefs = await AppPreferences.load();
      final saved = ReplayGainSettings(mode: ReplayGainMode.track);
      await prefs.setReplayGain(saved);
      store.failWrites = true;
      await expectLater(
        prefs.setReplayGain(saved.copyWith(mode: ReplayGainMode.album)),
        throwsStateError,
      );
      expect(prefs.replayGain, saved);
    },
  );

  test(
    'dependency graph restores and saves without opening a source',
    () async {
      final prefs = await AppPreferences.load();
      final saved = ReplayGainSettings(
        mode: ReplayGainMode.album,
        preampDb: -1,
      );
      await prefs.setReplayGain(saved);
      final backend = _Backend();
      final deps = AppDependencies.createInMemory(
        preferences: prefs,
        replayGainBackend: backend,
      );
      final controller = deps.replayGain!;
      try {
        await controller.initialize();
        expect(backend.applied, [saved]);
        expect(deps.playbackCoordinator.currentTrack, isNull);
        final updated = saved.copyWith(
          mode: ReplayGainMode.track,
          fallbackDb: -2,
        );
        await controller.update(updated);
        expect(prefs.replayGain, updated);
        expect(controller.settings, updated);
      } finally {
        await deps.dispose();
      }
      final restored = _Backend();
      final rebuilt = AppDependencies.createInMemory(
        preferences: await AppPreferences.load(),
        replayGainBackend: restored,
      );
      try {
        await rebuilt.replayGain!.initialize();
        expect(restored.applied.single, prefs.replayGain);
      } finally {
        await rebuilt.dispose();
      }
    },
  );

  test(
    'dependency close drains settings before releasing the native owner',
    () async {
      final prefs = await AppPreferences.load();
      final entered = Completer<void>();
      final release = Completer<void>();
      final backend = _Backend()
        ..onApply = (_) async {
          entered.complete();
          await release.future;
        };
      final engine = _Engine();
      final deps = AppDependencies.createInMemory(
        preferences: prefs,
        playbackEngine: engine,
        replayGainBackend: backend,
      );
      final value = ReplayGainSettings(mode: ReplayGainMode.track);
      final update = deps.replayGain!.update(value);
      await entered.future;
      final closing = deps.dispose();
      try {
        await Future<void>.delayed(Duration.zero);
        expect(engine.disposed, isFalse);
      } finally {
        release.complete();
        await update;
        await closing;
      }
      expect(engine.disposed, isTrue);
      expect(prefs.replayGain, value);
      await deps.replayGain!.update(ReplayGainSettings());
      expect(backend.applied, [value]);
    },
  );

  test('failed restoration still permits the application to dispose', () async {
    final prefs = await AppPreferences.load();
    await prefs.setReplayGain(ReplayGainSettings(mode: ReplayGainMode.album));
    final backend = _Backend()
      ..onApply = (_) async => throw StateError('Native option rejected');
    final engine = _Engine();
    final deps = AppDependencies.createInMemory(
      preferences: prefs,
      playbackEngine: engine,
      replayGainBackend: backend,
    );
    await deps.replayGain!.initialize();
    expect(deps.replayGain!.errorMessage, isNotNull);
    expect(deps.replayGain!.settings.mode, ReplayGainMode.off);
    await deps.dispose();
    expect(engine.disposed, isTrue);
    expect(prefs.replayGain.mode, ReplayGainMode.album);
  });

  Future<({Directory directory, List<MusicTrack> tracks})> localQueue() async {
    final directory = await Directory.systemTemp.createTemp(
      'tuneberth-resume-',
    );
    final tracks = <MusicTrack>[];
    for (var index = 0; index < 2; index++) {
      final file = File('${directory.path}/$index.wav');
      await file.writeAsBytes([1, 2, 3, 4]);
      tracks.add(
        MusicTrack(
          id: 'resume:$index',
          sourceId: directory.path,
          sourceType: MusicSourceType.local,
          title: 'Resume $index',
          filePath: file.path,
          duration: const Duration(minutes: 1),
        ),
      );
    }
    return (directory: directory, tracks: tracks);
  }

  test(
    'unconfirmed DSP resume stays paused without reloading or losing position',
    () async {
      final fixture = await localQueue();
      final engine = _Engine();
      final deps = AppDependencies.createInMemory(playbackEngine: engine);
      try {
        final playback = deps.playbackCoordinator;
        await playback.playQueue(fixture.tracks);
        await playback.pause();
        await playback.seek(const Duration(seconds: 9));
        engine.beforePlay = () async => throw StateError('响度状态未确认，请关闭响度补偿或重试');
        await playback.play();
        expect(playback.state.status, PlaybackStatus.paused);
        expect(playback.position, const Duration(seconds: 9));
        expect(playback.errorMessage, '响度状态未确认，请关闭响度补偿或重试');
        expect(engine.loads, 1);
        engine.beforePlay = null;
        await playback.play();
        await Future<void>.delayed(Duration.zero);
        expect(playback.isPlaying, isTrue);
        expect(playback.errorMessage, isNull);
        expect(engine.loads, 1);
      } finally {
        await deps.dispose();
        await fixture.directory.delete(recursive: true);
      }
    },
  );

  test('late resume failure cannot pause a newly selected track', () async {
    final fixture = await localQueue();
    final engine = _Engine();
    final deps = AppDependencies.createInMemory(playbackEngine: engine);
    final entered = Completer<void>();
    final release = Completer<void>();
    try {
      final playback = deps.playbackCoordinator;
      await playback.playQueue(fixture.tracks);
      await playback.pause();
      engine.beforePlay = () async {
        engine.beforePlay = null;
        entered.complete();
        await release.future;
        throw StateError('Previous native resume rejected');
      };
      final resuming = playback.play();
      await entered.future;
      await playback.playQueueIndex(1);
      await Future<void>.delayed(Duration.zero);
      release.complete();
      await resuming;
      expect(playback.currentTrack?.id, fixture.tracks[1].id);
      expect(playback.isPlaying, isTrue);
      expect(playback.errorMessage, isNull);
    } finally {
      if (!release.isCompleted) release.complete();
      await deps.dispose();
      await fixture.directory.delete(recursive: true);
    }
  });
}
