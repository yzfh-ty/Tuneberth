import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/app/app_dependencies.dart';
import 'package:tuneberth/app/app_process_services.dart';
import 'package:tuneberth/app/app_runtime_host.dart';
import 'package:tuneberth/app/app_startup_controller.dart';
import 'package:tuneberth/features/playback/data/media_kit_playback_engine.dart';
import 'package:tuneberth/features/playback/domain/system_media_session.dart';

class _Engine extends NoopPlaybackEngine {
  int closes = 0;
  int plays = 0;
  int closeFailures = 0;
  Completer<void>? closeGate;
  final closeEntered = Completer<void>();

  @override
  Future<void> play() async {
    plays++;
    await super.play();
  }

  @override
  Future<void> dispose() async {
    closes++;
    if (!closeEntered.isCompleted) closeEntered.complete();
    await closeGate?.future;
    if (closeFailures > 0) {
      closeFailures--;
      throw StateError('Native close unconfirmed');
    }
    await super.dispose();
  }
}

AppRuntimeHost _runtime(_Engine engine) => AppRuntimeHost(
  process: AppProcessServices(
    createMediaSession: () async => const NoopSystemMediaSession(),
  ),
  createGraph: (_) async =>
      AppDependencies.createInMemory(playbackEngine: engine),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('successful startup is published once and repeated starts do not replay audio', () async {
    var factories = 0;
    final engine = _Engine();
    final controller = AppStartupController(
      createRuntime: () {
        factories++;
        return _runtime(engine);
      },
    );
    addTearDown(() async {
      await controller.close();
      controller.dispose();
    });
    final first = controller.start();
    expect(controller.start(), same(first));
    await first;
    expect(controller.phase, AppStartupPhase.ready);
    expect(controller.runtime!.isReady, isTrue);
    await controller.start();
    expect(factories, 1);
    expect(engine.plays, 0);
  });

  test('failed construction is retained through failed cleanup before creating a replacement', () async {
    var factories = 0;
    final oldEngine = _Engine()..closeFailures = 2;
    final replacement = _Engine();
    final startupFailure = StateError('Initial graph failed');
    final controller = AppStartupController(
      createRuntime: () {
        factories++;
        if (factories > 1) return _runtime(replacement);
        final process = AppProcessServices(
          createMediaSession: () async => const NoopSystemMediaSession(),
        );
        return AppRuntimeHost(
          process: process,
          createGraph: (services) async {
            final graph = AppDependencies.createInMemory(
              playbackEngine: oldEngine,
            );
            final construction = services.retainGraphConstruction(
              graph.dispose,
            );
            try {
              throw startupFailure;
            } finally {
              try {
                await construction.rollback();
              } catch (_) {
                // Production builders retain the same unconfirmed rollback.
              }
            }
          },
        );
      },
    );
    addTearDown(() async {
      oldEngine.closeFailures = 0;
      await controller.close();
      controller.dispose();
    });
    await expectLater(controller.start(), throwsA(same(startupFailure)));
    expect(controller.phase, AppStartupPhase.failed);
    expect(controller.runtime, isNull);
    expect(controller.canRetry, isTrue);
    await expectLater(controller.retry(), throwsStateError);
    expect(factories, 1);
    expect(oldEngine.closes, 2);
    expect(controller.cleanupFailure, isNotNull);
    await controller.retry();
    expect(oldEngine.closes, 3);
    expect(factories, 2);
    expect(controller.generation, 2);
    expect(controller.phase, AppStartupPhase.ready);
    expect(replacement.plays, 0);
  });

  test(
    'close withdraws an accepted startup and drains its late graph',
    () async {
      final engine = _Engine();
      final factoryEntered = Completer<void>();
      final factoryResult = Completer<AppDependencies>();
      final controller = AppStartupController(
        createRuntime: () => AppRuntimeHost(
          process: AppProcessServices(
            createMediaSession: () async => const NoopSystemMediaSession(),
          ),
          createGraph: (_) {
            factoryEntered.complete();
            return factoryResult.future;
          },
        ),
      );
      addTearDown(() async {
        if (!factoryResult.isCompleted) {
          factoryResult.complete(
            AppDependencies.createInMemory(playbackEngine: engine),
          );
        }
        await controller.close();
        controller.dispose();
      });
      final starting = controller.start();
      final rejected = expectLater(starting, throwsStateError);
      await factoryEntered.future;
      var closed = false;
      final closing = controller.close().then((_) => closed = true);
      await Future<void>.delayed(Duration.zero);
      expect(closed, isFalse);
      expect(controller.runtime, isNull);
      factoryResult.complete(
        AppDependencies.createInMemory(playbackEngine: engine),
      );
      await rejected;
      await closing;
      expect(engine.closes, 1);
      expect(engine.plays, 0);
      expect(controller.phase, AppStartupPhase.closed);
      await expectLater(controller.retry(), throwsStateError);
    },
  );

  test(
    'shutdown failure retries the same runtime and cannot return to startup',
    () async {
      var factories = 0;
      final engine = _Engine()..closeFailures = 1;
      final controller = AppStartupController(
        createRuntime: () {
          factories++;
          return _runtime(engine);
        },
      );
      addTearDown(() async {
        engine.closeFailures = 0;
        await controller.close();
        controller.dispose();
      });
      await controller.start();
      await expectLater(controller.close(), throwsStateError);
      expect(controller.phase, AppStartupPhase.closeFailed);
      expect(controller.closeFailure, isNotNull);
      expect(controller.runtime, isNull);
      await expectLater(controller.start(), throwsStateError);
      await controller.close();
      expect(factories, 1);
      expect(engine.closes, 2);
      expect(controller.phase, AppStartupPhase.closed);
    },
  );

  test(
    'synchronous factory reentry into close still retires its returned runtime',
    () async {
      late AppStartupController controller;
      Future<void>? closing;
      var graphFactories = 0;
      final process = AppProcessServices(
        createMediaSession: () async => const NoopSystemMediaSession(),
      );
      controller = AppStartupController(
        createRuntime: () {
          closing = controller.close();
          return AppRuntimeHost(
            process: process,
            createGraph: (_) async {
              graphFactories++;
              return AppDependencies.createInMemory();
            },
          );
        },
      );
      addTearDown(() async {
        await controller.close();
        controller.dispose();
      });
      await expectLater(controller.start(), throwsStateError);
      await closing;
      expect(controller.phase, AppStartupPhase.closed);
      expect(graphFactories, 0);
      await expectLater(process.acquireMediaSession(), throwsStateError);
    },
  );

  test(
    'concurrent retry waits for the old close before one replacement factory',
    () async {
      var factories = 0;
      final closeEntered = Completer<void>();
      final closeGate = Completer<void>();
      final controller = AppStartupController(
        createRuntime: () {
          factories++;
          if (factories > 1) return _runtime(_Engine());
          final process = AppProcessServices(
            createMediaSession: () async => const NoopSystemMediaSession(),
          );
          return AppRuntimeHost(
            process: process,
            createGraph: (services) async {
              final construction = services.retainGraphConstruction(() async {
                if (!closeEntered.isCompleted) closeEntered.complete();
                await closeGate.future;
              });
              // Leave failed cleanup owned by its process, as a failed factory.
              unawaited(construction.rollback());
              throw StateError('Initial startup failed');
            },
          );
        },
      );
      addTearDown(() async {
        if (!closeGate.isCompleted) closeGate.complete();
        await controller.close();
        controller.dispose();
      });
      await expectLater(controller.start(), throwsStateError);
      await closeEntered.future;
      final first = controller.retry();
      expect(controller.retry(), same(first));
      await Future<void>.delayed(Duration.zero);
      expect(factories, 1);
      closeGate.complete();
      await first;
      expect(factories, 2);
      expect(controller.phase, AppStartupPhase.ready);
    },
  );
}
