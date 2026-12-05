import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/app/app_dependencies.dart';
import 'package:tuneberth/core/storage/music_database.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/playback/data/media_kit_playback_engine.dart';
import 'package:tuneberth/features/playback/domain/crossfade_control.dart';
import 'package:tuneberth/features/playback/domain/playback_engine.dart';
import 'package:tuneberth/features/playback/domain/playback_source.dart';
import 'package:tuneberth/features/playback/domain/playback_transition.dart';

void main() {
  test(
    'in-memory dependencies expose the injected crossfade control',
    () async {
      final engine = _CrossfadeEngine();
      final dependencies = AppDependencies.createInMemory(
        playbackEngine: engine,
      );
      addTearDown(dependencies.dispose);

      final controller = dependencies.crossfade!;
      expect(controller.supported, isTrue);
      await controller.initialize();
      await controller.update(
        const CrossfadeSettings(enabled: true, duration: Duration(seconds: 3)),
      );

      expect(engine.crossfadeSettings.enabled, isTrue);
      expect(engine.crossfadeSettings.duration, const Duration(seconds: 3));
      expect(controller.settings, engine.crossfadeSettings);
    },
  );

  test('single-deck dependencies do not claim crossfade support', () async {
    final dependencies = AppDependencies.createInMemory();
    addTearDown(dependencies.dispose);

    expect(dependencies.crossfade!.supported, isFalse);
    expect(dependencies.crossfade!.capability.available, isFalse);
  });

  test(
    'settings replace the coordinator plan before native identity commit',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'tuneberth-crossfade-wiring-',
      );
      final file = await File('${directory.path}/audio.wav').writeAsBytes([0]);
      final tracks = [
        for (var i = 0; i < 2; i++)
          MusicTrack(
            id: 'local:$i',
            sourceId: 'local',
            sourceType: MusicSourceType.local,
            title: 'Track $i',
            filePath: file.path,
            duration: const Duration(seconds: 30),
          ),
      ];
      final engine = _PlannedCrossfadeEngine();
      final dependencies = AppDependencies.createInMemory(
        playbackEngine: engine,
      );
      addTearDown(() async {
        await dependencies.dispose();
        await directory.delete(recursive: true);
      });
      await dependencies.crossfade!.initialize();
      await dependencies.playbackCoordinator.playQueue(tracks);
      engine.nearEnd();
      await _until(() => engine.prepared != null);
      final oldPlan = engine.prepared!;
      expect(oldPlan.strategy, SuccessorTransitionStrategy.nativeQueue);

      await dependencies.crossfade!.update(
        const CrossfadeSettings(enabled: true, duration: Duration(seconds: 3)),
      );
      await _until(() => engine.preparations.length == 2);
      final replacement = engine.prepared!;
      expect(identical(replacement.planToken, oldPlan.planToken), isFalse);
      expect(replacement.toOccurrence.trackId, oldPlan.toOccurrence.trackId);
      expect(replacement.strategy, SuccessorTransitionStrategy.crossfade);
      expect(replacement.crossfadeDuration, const Duration(seconds: 3));
      expect(engine.cancelledTokens, contains(oldPlan.planToken));

      engine.commit();
      await _until(
        () =>
            dependencies.playbackCoordinator.currentTrack?.id == tracks[1].id &&
            dependencies.playbackCoordinator.status == PlaybackStatus.playing,
      );
      expect(dependencies.playbackCoordinator.playbackFailure, isNull);
      expect(dependencies.playbackCoordinator.status, PlaybackStatus.playing);
      expect(engine.loads, hasLength(1));
    },
  );

  test('native deck disposal precedes closing the settings owner', () async {
    final events = <String>[];
    final engine = _CrossfadeEngine(onDispose: () => events.add('native'));
    final dependencies = AppDependencies.createInMemory(
      playbackEngine: engine,
      closePlaybackSettings: () async {
        events.add('settings');
      },
    );

    final firstDisposal = dependencies.dispose();
    final secondDisposal = dependencies.dispose();
    expect(identical(firstDisposal, secondDisposal), isTrue);
    await firstDisposal;
    await dependencies.dispose();

    expect(events, ['native', 'settings']);
  });

  test(
    'failed native disposal retains settings and permits an owning retry',
    () async {
      final database = await MusicDatabase.openInMemory();
      var settingsClosed = false;
      final engine = _CrossfadeEngine()..failDisposeOnce = true;
      final dependencies = AppDependencies.createInMemory(
        database: database,
        playbackEngine: engine,
        closePlaybackSettings: () async {
          settingsClosed = true;
        },
      );
      addTearDown(() async {
        if (!settingsClosed) await dependencies.dispose();
      });

      await expectLater(dependencies.dispose(), throwsStateError);
      expect(settingsClosed, isFalse);
      expect(await database.getAllTracks(), isEmpty);

      await dependencies.dispose();
      expect(settingsClosed, isTrue);
      expect(engine.successfulDisposals, 1);
      await expectLater(database.getAllTracks(), throwsA(anything));
    },
  );
}

Future<void> _until(bool Function() predicate) async {
  for (var i = 0; i < 300 && !predicate(); i++) {
    await Future<void>.delayed(const Duration(milliseconds: 1));
  }
  expect(predicate(), isTrue, reason: 'Playback operation did not complete');
}

/// Its settings setter invalidates the raw candidate just like the production
/// composite. The test must also replace the coordinator's accepted plan.
final class _PlannedCrossfadeEngine extends NoopPlaybackEngine
    implements CrossfadeControl, SuccessorPlaybackControl {
  final _states = StreamController<PlaybackState>.broadcast();
  final _transitions = StreamController<PlaybackTransition>.broadcast(
    sync: true,
  );
  final loads = <PlaybackSource>[];
  final preparations = <SuccessorPlan>[];
  final cancelledTokens = <Object>[];
  SuccessorPlan? prepared;
  PlaybackOccurrence? _occurrence;
  PlaybackState _state = const PlaybackState(status: PlaybackStatus.idle);
  CrossfadeSettings _settings = const CrossfadeSettings();

  @override
  Stream<PlaybackState> get states => _states.stream;
  @override
  Stream<PlaybackTransition> get transitions => _transitions.stream;
  @override
  PlaybackOccurrence? get currentOccurrence => _occurrence;
  @override
  CrossfadeSettings get crossfadeSettings => _settings;
  @override
  CrossfadeCapability get crossfadeCapability =>
      const CrossfadeCapability(available: true);
  @override
  SuccessorCapability get successorCapability =>
      const SuccessorCapability(nativeAvailable: true);
  @override
  Stream<OutgoingPlaybackEnded> get outgoingPlaybackEnded =>
      const Stream<OutgoingPlaybackEnded>.empty();
  @override
  Duration get successorPreparationLeadTime => const Duration(seconds: 8);

  void _emit(PlaybackState value) {
    _state = value.copyWith(occurrenceToken: _occurrence?.token);
    _states.add(_state);
  }

  void nearEnd() => _emit(
    _state.copyWith(
      status: PlaybackStatus.playing,
      position: const Duration(seconds: 26),
    ),
  );

  void commit() {
    final plan = prepared!;
    prepared = null;
    _occurrence = plan.toOccurrence;
    _transitions.add(
      PlaybackTransition(
        planToken: plan.planToken,
        fromOccurrence: plan.fromOccurrence,
        toOccurrence: plan.toOccurrence,
        incomingPosition: Duration.zero,
        outgoingFinalPosition: const Duration(seconds: 26),
        reason: PlaybackTransitionReason.crossfadeIdentityCommit,
      ),
    );
    _emit(
      PlaybackState(
        status: PlaybackStatus.playing,
        trackId: plan.toOccurrence.trackId,
        duration: const Duration(seconds: 30),
      ),
    );
  }

  @override
  Future<void> setCrossfadeSettings(CrossfadeSettings settings) async {
    settings.validate();
    prepared = null;
    _settings = settings;
  }

  @override
  Future<void> finishOutgoingPlayback() async {}

  @override
  Future<void> load(
    PlaybackSource source, {
    Duration position = Duration.zero,
  }) async {
    loads.add(source);
    _occurrence = PlaybackOccurrence(trackId: source.trackId);
    _emit(
      PlaybackState(
        status: PlaybackStatus.paused,
        trackId: source.trackId,
        position: position,
        duration: const Duration(seconds: 30),
      ),
    );
  }

  @override
  Future<void> play() async =>
      _emit(_state.copyWith(status: PlaybackStatus.playing));
  @override
  Future<void> pause() async =>
      _emit(_state.copyWith(status: PlaybackStatus.paused));
  @override
  Future<void> seek(Duration position) async =>
      _emit(_state.copyWith(position: position));
  @override
  Future<void> stop() async {
    _occurrence = null;
    _emit(const PlaybackState(status: PlaybackStatus.idle));
  }

  @override
  Future<PreparedSuccessor> prepareNext(SuccessorPlan plan) async {
    preparations.add(plan);
    prepared = plan;
    return PreparedSuccessor(
      planToken: plan.planToken,
      level: SuccessorPreparationLevel.nativeQueued,
    );
  }

  @override
  Future<void> cancelPreparedNext([Object? planToken]) async {
    if (planToken == null || identical(planToken, prepared?.planToken)) {
      final cancelled = prepared;
      if (cancelled != null) cancelledTokens.add(cancelled.planToken);
      prepared = null;
    }
  }

  @override
  Future<void> dispose() async {
    await _states.close();
    await _transitions.close();
    await super.dispose();
  }
}

final class _CrossfadeEngine extends NoopPlaybackEngine
    implements CrossfadeControl {
  _CrossfadeEngine({this.onDispose});

  final void Function()? onDispose;
  bool failDisposeOnce = false;
  int successfulDisposals = 0;
  CrossfadeSettings _settings = const CrossfadeSettings();

  @override
  CrossfadeSettings get crossfadeSettings => _settings;
  @override
  CrossfadeCapability get crossfadeCapability =>
      const CrossfadeCapability(available: true);
  @override
  Stream<OutgoingPlaybackEnded> get outgoingPlaybackEnded =>
      const Stream<OutgoingPlaybackEnded>.empty();
  @override
  Duration get successorPreparationLeadTime => const Duration(seconds: 8);
  @override
  Future<void> setCrossfadeSettings(CrossfadeSettings settings) async {
    settings.validate();
    _settings = settings;
  }

  @override
  Future<void> finishOutgoingPlayback() async {}

  @override
  Future<void> dispose() async {
    if (failDisposeOnce) {
      failDisposeOnce = false;
      throw StateError('Native reader retirement is not confirmed');
    }
    if (successfulDisposals != 0) return;
    onDispose?.call();
    await super.dispose();
    successfulDisposals++;
  }
}
