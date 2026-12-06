import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/app/app_dependencies.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/playback/data/media_kit_playback_engine.dart';
import 'package:tuneberth/features/playback/domain/playback_engine.dart';
import 'package:tuneberth/features/playback/domain/playback_source.dart';
import 'package:tuneberth/features/playback/domain/system_media_health.dart';
import 'package:tuneberth/features/playback/domain/system_media_session.dart';

const _recoverable = SystemMediaHealth(
  status: SystemMediaStatus.degraded,
  message: '系统媒体控制暂不可用，可以重新连接或重发。',
  canReconnect: true,
  canRepublish: true,
);

const _ready = SystemMediaHealth(
  status: SystemMediaStatus.ready,
  message: '系统媒体控制已连接。',
  canRepublish: true,
);

// A managed-document identity resolves without disk or HTTP access. The fake
// engine accepts it entirely in memory; no Android provider or player is used.
const _track = MusicTrack(
  id: 'local:health-test',
  sourceId: 'health-test',
  sourceType: MusicSourceType.local,
  title: 'Health test track',
  filePath: 'content://tuneberth.test/audio/health-test',
  duration: Duration(minutes: 3),
);

final class _RecordingEngine extends NoopPlaybackEngine {
  final audioActions = <String>[];
  final disposeEntered = Completer<void>();
  final disposeCompleted = Completer<void>();
  Completer<void>? disposeGate;
  int disposeCalls = 0;
  bool disposed = false;

  @override
  Future<void> load(
    PlaybackSource source, {
    Duration position = Duration.zero,
  }) async {
    audioActions.add('load:${source.trackId}');
    await super.load(source, position: position);
  }

  @override
  Future<void> play() async {
    audioActions.add('play');
    await super.play();
  }

  @override
  Future<void> pause() async {
    audioActions.add('pause');
    await super.pause();
  }

  @override
  Future<void> seek(Duration position) async {
    audioActions.add('seek:${position.inMicroseconds}');
    await super.seek(position);
  }

  @override
  Future<void> stop() async {
    audioActions.add('stop');
    await super.stop();
  }

  @override
  Future<void> dispose() async {
    disposeCalls++;
    if (!disposeEntered.isCompleted) disposeEntered.complete();
    await disposeGate?.future;
    await super.dispose();
    disposed = true;
    if (!disposeCompleted.isCompleted) disposeCompleted.complete();
  }
}

class _PlainSession implements SystemMediaSession {
  final events = <String>[];
  final disposeEntered = Completer<void>();
  SystemMediaControls? controls;
  Completer<void>? disposeGate;
  Object? disposeError;
  Future<void>? _disposing;
  int disposeCalls = 0;
  bool disposed = false;

  @override
  void bindControls(SystemMediaControls controls) {
    events.add('bind');
    this.controls = controls;
  }

  @override
  Future<void> updateMetadata(MusicTrack? track) async =>
      events.add('metadata');

  @override
  Future<void> updateQueueMetadata(
    List<MusicTrack> tracks,
    int currentIndex,
  ) async => events.add('queue');

  @override
  Future<void> updatePlaybackState(
    PlaybackState state, {
    bool canGoNext = false,
    bool canGoPrevious = false,
  }) async => events.add('state');

  @override
  Future<void> dispose() => _disposing ??= _disposeSession();

  Future<void> _disposeSession() async {
    disposeCalls++;
    controls = null;
    disposeEntered.complete();
    await disposeGate?.future;
    final error = disposeError;
    if (error != null) throw error;
    disposed = true;
  }
}

final class _DiagnosticSession extends _PlainSession
    implements SystemMediaDiagnostics {
  _DiagnosticSession({SystemMediaHealth initialHealth = _recoverable})
    : _health = initialHealth {
    _changes = StreamController<SystemMediaHealth>.broadcast(
      sync: true,
      onListen: () => listens++,
      onCancel: () => cancellations++,
    );
  }

  late final StreamController<SystemMediaHealth> _changes;
  SystemMediaHealth _health;
  Future<void> Function()? onReconnect;
  Future<void> Function()? onRepublish;
  int reconnectCalls = 0;
  int republishCalls = 0;
  int listens = 0;
  int cancellations = 0;

  bool get hasHealthListener => _changes.hasListener;

  @override
  SystemMediaHealth get health => _health;

  @override
  Stream<SystemMediaHealth> get healthChanges => _changes.stream;

  void emit(SystemMediaHealth value) {
    _health = value;
    _changes.add(value);
  }

  @override
  Future<void> reconnect() async {
    reconnectCalls++;
    events.add('reconnect');
    await onReconnect?.call();
  }

  @override
  Future<void> republishLatest() async {
    republishCalls++;
    events.add('republish');
    await onRepublish?.call();
  }

  @override
  Future<void> _disposeSession() async {
    try {
      await super._disposeSession();
    } finally {
      await _changes.close();
    }
  }
}

Future<({AppDependencies deps, _RecordingEngine engine})> _fixture(
  SystemMediaSession session, {
  Object? expectedDisposeError,
  bool disposeAutomatically = true,
}) async {
  final engine = _RecordingEngine();
  final deps = AppDependencies.createInMemory(
    playbackEngine: engine,
    mediaSession: session,
  );
  if (disposeAutomatically) {
    addTearDown(() async {
      if (session is _PlainSession) {
        final gate = session.disposeGate;
        if (gate != null && !gate.isCompleted) gate.complete();
      }
      final gate = engine.disposeGate;
      if (gate != null && !gate.isCompleted) gate.complete();
      if (expectedDisposeError == null) {
        await deps.dispose();
      } else {
        await expectLater(deps.dispose(), throwsA(same(expectedDisposeError)));
      }
    });
  }
  // Let the coordinator's ordinary volume/mute/device initialization settle
  // before counting health notifications or recording recovery side effects.
  await Future<void>.delayed(Duration.zero);
  return (deps: deps, engine: engine);
}

Future<void> _expectNoUnhandledErrors(
  Future<void> Function(List<Object> errors) body,
) async {
  final errors = <Object>[];
  final completed = Completer<void>();
  // Keep every expected failed disposal Future inside its originating error
  // zone. The outer completer transports assertion failures without making a
  // cross-zone failed Future appear permanently pending.
  runZonedGuarded<void>(() {
    unawaited(() async {
      try {
        await body(errors);
        completed.complete();
      } catch (error, stackTrace) {
        completed.completeError(error, stackTrace);
      }
    }());
  }, (error, _) => errors.add(error));
  await completed.future;
  await Future<void>.delayed(Duration.zero);
  expect(errors, isEmpty);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'coordinator exposes current diagnostics and notifies on health changes',
    () async {
      final session = _DiagnosticSession();
      final f = await _fixture(session);
      final coordinator = f.deps.playbackCoordinator;
      expect(coordinator.systemMediaHealth, same(_recoverable));
      expect(session.listens, 1);
      expect(session.hasHealthListener, isTrue);
      var notifications = 0;
      coordinator.addListener(() => notifications++);

      const reconnecting = SystemMediaHealth(
        status: SystemMediaStatus.reconnecting,
        message: '正在重新连接系统媒体控制。',
      );
      session.emit(reconnecting);
      expect(coordinator.systemMediaHealth, same(reconnecting));
      expect(coordinator.systemMediaHealth!.isBusy, isTrue);
      session.emit(_ready);

      expect(notifications, 2);
      expect(coordinator.systemMediaHealth, same(_ready));
      expect(coordinator.systemMediaHealth!.hasError, isFalse);
      expect(session.events, ['bind']);
      expect(f.engine.audioActions, isEmpty);
    },
  );

  test(
    'sessions without diagnostics keep health controls hidden and inert',
    () async {
      final session = _PlainSession();
      final f = await _fixture(session);
      final coordinator = f.deps.playbackCoordinator;
      expect(coordinator.systemMediaHealth, isNull);

      await expectLater(coordinator.reconnectSystemMedia(), completes);
      await expectLater(coordinator.republishSystemMedia(), completes);

      expect(session.events, ['bind']);
      expect(f.engine.audioActions, isEmpty);
    },
  );

  test(
    'recovery commands honor the latest independent capability flags',
    () async {
      final session = _DiagnosticSession(initialHealth: _ready);
      final f = await _fixture(session);
      final coordinator = f.deps.playbackCoordinator;
      for (final status in SystemMediaStatus.values) {
        session.emit(SystemMediaHealth(status: status, message: '暂不可恢复。'));
        await coordinator.reconnectSystemMedia();
        await coordinator.republishSystemMedia();
      }
      expect(session.reconnectCalls, 0);
      expect(session.republishCalls, 0);

      session.emit(
        const SystemMediaHealth(
          status: SystemMediaStatus.degraded,
          message: '允许重新连接。',
          canReconnect: true,
        ),
      );
      await coordinator.reconnectSystemMedia();
      await coordinator.republishSystemMedia();
      expect(session.reconnectCalls, 1);
      expect(session.republishCalls, 0);

      session.emit(_ready);
      await coordinator.reconnectSystemMedia();
      await coordinator.republishSystemMedia();
      expect(session.reconnectCalls, 1);
      expect(session.republishCalls, 1);
      expect(f.engine.audioActions, isEmpty);
    },
  );

  test(
    'reconnect and republish leave active audio and its timeline untouched',
    () async {
      final session = _DiagnosticSession();
      final f = await _fixture(session);
      final coordinator = f.deps.playbackCoordinator;
      await coordinator.playQueue([_track]);
      await coordinator.seek(const Duration(seconds: 23));
      await Future<void>.delayed(Duration.zero);
      expect(coordinator.isPlaying, isTrue);
      final audioBefore = List<String>.of(f.engine.audioActions);
      final eventsBefore = List<String>.of(session.events);
      final positionBefore = coordinator.position;
      final statusBefore = coordinator.status;
      final queueBefore = coordinator.queue.map((track) => track.id).toList();
      session.onReconnect = () async {
        session.emit(
          const SystemMediaHealth(
            status: SystemMediaStatus.reconnecting,
            message: '正在重新连接。',
          ),
        );
        session.emit(_ready);
      };

      await coordinator.reconnectSystemMedia();
      await coordinator.republishSystemMedia();

      expect(session.reconnectCalls, 1);
      expect(session.republishCalls, 1);
      expect(session.events, [...eventsBefore, 'reconnect', 'republish']);
      expect(f.engine.audioActions, audioBefore);
      expect(coordinator.status, statusBefore);
      expect(coordinator.position, positionBefore);
      expect(coordinator.currentTrack, same(_track));
      expect(coordinator.queue.map((track) => track.id), queueBefore);
    },
  );

  for (final reconnect in [false, true]) {
    test(
      '${reconnect ? 'reconnect' : 'republish'} waits for session completion',
      () async {
        final session = _DiagnosticSession();
        final f = await _fixture(session);
        final coordinator = f.deps.playbackCoordinator;
        final gate = Completer<void>();
        if (reconnect) {
          session.onReconnect = () => gate.future;
        } else {
          session.onRepublish = () => gate.future;
        }
        var completed = false;
        final operation =
            (reconnect
                    ? coordinator.reconnectSystemMedia()
                    : coordinator.republishSystemMedia())
                .then((_) => completed = true);
        try {
          await Future<void>.delayed(Duration.zero);
          expect(completed, isFalse);
          expect(session.reconnectCalls, reconnect ? 1 : 0);
          expect(session.republishCalls, reconnect ? 0 : 1);
          expect(f.engine.audioActions, isEmpty);
        } finally {
          gate.complete();
        }
        await operation;
        expect(completed, isTrue);
      },
    );

    test(
      '${reconnect ? 'reconnect' : 'republish'} failure stays isolated from audio',
      () async {
        final session = _DiagnosticSession();
        final f = await _fixture(session);
        final coordinator = f.deps.playbackCoordinator;
        Future<void> fail() async =>
            throw StateError('private native diagnostic');
        if (reconnect) {
          session.onReconnect = fail;
        } else {
          session.onRepublish = fail;
        }

        await expectLater(
          reconnect
              ? coordinator.reconnectSystemMedia()
              : coordinator.republishSystemMedia(),
          completes,
        );

        expect(session.reconnectCalls, reconnect ? 1 : 0);
        expect(session.republishCalls, reconnect ? 0 : 1);
        expect(coordinator.systemMediaHealth, same(_recoverable));
        expect(coordinator.playbackFailure, isNull);
        expect(f.engine.audioActions, isEmpty);
      },
    );
  }

  test(
    'close cancels health subscription and awaits session disposal once',
    () async {
      final session = _DiagnosticSession()..disposeGate = Completer<void>();
      final f = await _fixture(session);
      final coordinator = f.deps.playbackCoordinator;
      var notifications = 0;
      coordinator.addListener(() => notifications++);
      var closed = false;
      final closing = coordinator.close();
      final completion = closing.then((_) => closed = true);
      await session.disposeEntered.future;

      expect(session.cancellations, 1);
      expect(session.hasHealthListener, isFalse);
      expect(session.disposeCalls, 1);
      expect(session.disposed, isFalse);
      expect(closed, isFalse);
      expect(coordinator.close(), same(closing));
      session.emit(_ready);
      await coordinator.reconnectSystemMedia();
      await coordinator.republishSystemMedia();
      expect(notifications, 0);
      expect(session.reconnectCalls, 0);
      expect(session.republishCalls, 0);
      expect(f.engine.audioActions, isEmpty);

      session.disposeGate!.complete();
      await completion;
      expect(closed, isTrue);
      expect(session.disposed, isTrue);
      await coordinator.close();
      expect(session.disposeCalls, 1);
    },
  );

  test(
    'explicit coordinator retry preserves a sticky native session failure',
    () async {
      final failure = StateError('media session release was not confirmed');
      final session = _DiagnosticSession()..disposeError = failure;
      final f = await _fixture(session, expectedDisposeError: failure);
      final coordinator = f.deps.playbackCoordinator;
      await coordinator.playQueue([_track]);
      await Future<void>.delayed(Duration.zero);
      expect(coordinator.isPlaying, isTrue);
      final audioBefore = List<String>.of(f.engine.audioActions);

      final closing = coordinator.close();
      await expectLater(closing, throwsA(same(failure)));

      expect(coordinator.hasDrainedNonMediaOperations, isTrue);
      // A completed optional-lease failure allows an explicit retry. A sticky
      // native delegate must still report the original uncertainty; it is not
      // permission to replay controls or declare physical release successful.
      await expectLater(coordinator.close(), throwsA(same(failure)));
      expect(session.disposeCalls, 1);
      expect(session.cancellations, 1);
      expect(session.hasHealthListener, isFalse);
      expect(f.engine.audioActions, audioBefore);
      // The coordinator owns the media session; AppDependencies owns audio.
      expect(f.engine.disposeCalls, 0);
      await expectLater(f.deps.dispose(), throwsA(same(failure)));
      expect(f.engine.disposed, isTrue);
      expect(f.engine.disposeCalls, 1);
    },
  );

  test('dependency shutdown waits for audio release then retains the same media failure', () async {
    final failure = StateError('media session release was not confirmed');
    final session = _DiagnosticSession()..disposeError = failure;
    final f = await _fixture(session, expectedDisposeError: failure);
    final coordinator = f.deps.playbackCoordinator;
    await coordinator.playQueue([_track]);
    await Future<void>.delayed(Duration.zero);
    expect(coordinator.isPlaying, isTrue);
    f.engine.disposeGate = Completer<void>();

    final shuttingDown = f.deps.dispose();
    var reported = false;
    final observedFailure = expectLater(
      shuttingDown,
      throwsA(same(failure)),
    ).then((_) => reported = true);
    try {
      await f.engine.disposeEntered.future;
      await Future<void>.delayed(Duration.zero);
      expect(session.disposeCalls, 1);
      expect(f.engine.disposeCalls, 1);
      expect(f.engine.disposed, isFalse);
      expect(reported, isFalse);
    } finally {
      f.engine.disposeGate!.complete();
    }
    await observedFailure;

    expect(f.engine.disposed, isTrue);
    expect(reported, isTrue);
    final repeated = f.deps.dispose();
    expect(repeated, same(shuttingDown));
    await expectLater(repeated, throwsA(same(failure)));
    await expectLater(coordinator.close(), throwsA(same(failure)));
    expect(f.engine.disposeCalls, 1);
    expect(session.disposeCalls, 1);
  });

  for (final disposeDependencies in [false, true]) {
    test(
      '${disposeDependencies ? 'dependency' : 'coordinator'} fire-and-forget disposal observes media errors',
      () => _expectNoUnhandledErrors((unhandled) async {
        final failure = StateError('media session release was not confirmed');
        final session = _DiagnosticSession()..disposeError = failure;
        final f = await _fixture(session, disposeAutomatically: false);
        final coordinator = f.deps.playbackCoordinator;
        try {
          await coordinator.playQueue([_track]);
          await Future<void>.delayed(Duration.zero);
          expect(coordinator.isPlaying, isTrue);

          if (disposeDependencies) {
            unawaited(f.deps.dispose());
          } else {
            coordinator.dispose();
          }
          await session.disposeEntered.future;
          if (disposeDependencies) await f.engine.disposeCompleted.future;
          // Allow the failed Future to report an unhandled error before any
          // explicit close/dispose caller attaches its own error matcher.
          await Future<void>.delayed(Duration.zero);
          expect(unhandled, isEmpty);
          expect(session.disposeCalls, 1);
          await expectLater(coordinator.close(), throwsA(same(failure)));

          final shuttingDown = f.deps.dispose();
          await expectLater(shuttingDown, throwsA(same(failure)));
          expect(f.deps.dispose(), same(shuttingDown));
          await expectLater(f.deps.dispose(), throwsA(same(failure)));
          expect(f.engine.disposed, isTrue);
          expect(f.engine.disposeCalls, 1);
          expect(session.disposeCalls, 1);
          expect(unhandled, isEmpty);
        } finally {
          // This fixture is owned by the guarded zone, including observation
          // of its cached failed Future. No failed Future crosses error zones.
          await expectLater(f.deps.dispose(), throwsA(same(failure)));
        }
      }),
    );
  }

  test('unavailable fallback exposes safe restart guidance while audio remains usable', () async {
    final f = await _fixture(const UnavailableSystemMediaSession());
    final coordinator = f.deps.playbackCoordinator;
    final health = coordinator.systemMediaHealth!;
    expect(health.status, SystemMediaStatus.restartRequired);
    expect(health.hasError, isTrue);
    expect(health.isBusy, isFalse);
    expect(health.canReconnect, isFalse);
    expect(health.canRepublish, isFalse);
    expect(health.message, contains('请完全退出后重新打开'));
    expect(health.message, contains('若仍不可用'));
    expect(health.message, contains('应用内播放仍可使用'));
    expect(
      RegExp(r'https?://|access_token|refresh_token|Authorization|[A-Z]:[\\/]')
          .hasMatch(health.message),
      isFalse,
    );

    await coordinator.playQueue([_track]);
    await Future<void>.delayed(Duration.zero);
    expect(coordinator.isPlaying, isTrue);
    final audioBefore = List<String>.of(f.engine.audioActions);
    await coordinator.reconnectSystemMedia();
    await coordinator.republishSystemMedia();
    expect(f.engine.audioActions, audioBefore);
    expect(coordinator.currentTrack, same(_track));
    expect(coordinator.isPlaying, isTrue);
    expect(coordinator.playbackFailure, isNull);
  });
}
