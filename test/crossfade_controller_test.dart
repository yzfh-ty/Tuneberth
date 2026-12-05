import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/features/playback/domain/crossfade_control.dart';
import 'package:tuneberth/features/playback/presentation/crossfade_controller.dart';

final class _Backend implements CrossfadeControl {
  final applied = <CrossfadeSettings>[];
  Future<void> Function(CrossfadeSettings)? onApply;
  bool acknowledgeWithoutApplying = false;

  @override
  CrossfadeSettings crossfadeSettings = const CrossfadeSettings();

  @override
  CrossfadeCapability crossfadeCapability = const CrossfadeCapability(
    available: true,
  );

  @override
  Duration get successorPreparationLeadTime => const Duration(seconds: 5);

  @override
  Stream<OutgoingPlaybackEnded> get outgoingPlaybackEnded =>
      const Stream.empty();

  @override
  Future<void> finishOutgoingPlayback() async {}

  @override
  Future<void> setCrossfadeSettings(CrossfadeSettings settings) async {
    await onApply?.call(settings);
    applied.add(settings);
    if (!acknowledgeWithoutApplying) crossfadeSettings = settings;
  }
}

void main() {
  test('startup restores once after confirmation without saving', () async {
    final backend = _Backend();
    final entered = Completer<void>();
    final release = Completer<void>();
    final saved = <CrossfadeSettings>[];
    const initial = CrossfadeSettings(
      enabled: true,
      duration: Duration(seconds: 7),
    );
    backend.onApply = (_) async {
      entered.complete();
      await release.future;
    };
    final controller = CrossfadeController(
      backend: backend,
      initialSettings: initial,
      saveSettings: (value) async => saved.add(value),
    );
    final pending = controller.initialize();
    await entered.future;
    expect(controller.settings.enabled, isFalse);
    expect(controller.settings.duration, initial.duration);
    expect(controller.busy, isTrue);
    release.complete();
    await pending;
    await controller.initialize();
    expect(controller.settings, initial);
    expect(backend.applied, [initial]);
    expect(saved, isEmpty);
    expect(controller.busy, isFalse);
    await controller.close();
  });

  test(
    'host support remains configurable before a local source is loaded',
    () async {
      final backend = _Backend()
        ..crossfadeCapability = const CrossfadeCapability(
          available: false,
          unavailableReason: '交叉淡化当前仅支持无凭据的本机文件',
        );
      final controller = CrossfadeController(backend: backend);
      expect(controller.supported, isTrue);
      expect(controller.capability.available, isFalse);
      expect(controller.capability.unavailableReason, contains('本机文件'));
      const enabled = CrossfadeSettings(enabled: true);
      await controller.update(enabled);
      expect(controller.settings, enabled);
      backend.crossfadeCapability = const CrossfadeCapability(
        available: true,
        outputVerified: true,
      );
      expect(controller.capability.available, isTrue);
      expect(controller.capability.outputVerified, isTrue);
      await controller.close();
    },
  );

  test(
    'missing backend never enables or overwrites existing preferences',
    () async {
      final saved = <CrossfadeSettings>[];
      final controller = CrossfadeController(
        initialSettings: const CrossfadeSettings(
          enabled: true,
          duration: Duration(seconds: 9),
        ),
        saveSettings: (value) async => saved.add(value),
      );
      await controller.initialize();
      await controller.update(const CrossfadeSettings());
      await controller.retry();
      expect(controller.supported, isFalse);
      expect(controller.capability.available, isFalse);
      expect(controller.capability.unavailableReason, isNotEmpty);
      expect(controller.settings.enabled, isFalse);
      expect(controller.settings.duration, const Duration(seconds: 9));
      expect(controller.errorMessage, isNotNull);
      expect(saved, isEmpty);
      await controller.close();
    },
  );

  test('queued requests skip obsolete settings and serialize writes', () async {
    final entered = Completer<void>();
    final release = Completer<void>();
    final saved = <CrossfadeSettings>[];
    final backend = _Backend();
    var first = true;
    backend.onApply = (_) async {
      if (first) {
        first = false;
        entered.complete();
        await release.future;
      }
    };
    final controller = CrossfadeController(
      backend: backend,
      saveSettings: (value) async => saved.add(value),
    );
    const one = CrossfadeSettings(enabled: true);
    final two = one.copyWith(duration: const Duration(seconds: 5));
    final three = one.copyWith(duration: const Duration(seconds: 8));
    final pendingOne = controller.update(one);
    await entered.future;
    final pendingTwo = controller.update(two);
    final pendingThree = controller.update(three);
    expect(controller.settings.enabled, isFalse);
    expect(saved, isEmpty);
    release.complete();
    await Future.wait([pendingOne, pendingTwo, pendingThree]);
    expect(backend.applied, [one, three]);
    expect(saved, [one, three]);
    expect(controller.settings, three);
    expect(controller.busy, isFalse);
    await controller.close();
  });

  test(
    'native failure preserves confirmed settings and retries target',
    () async {
      final backend = _Backend();
      final saved = <CrossfadeSettings>[];
      final controller = CrossfadeController(
        backend: backend,
        saveSettings: (value) async => saved.add(value),
      );
      await controller.initialize();
      const target = CrossfadeSettings(enabled: true);
      backend.onApply = (_) async => throw StateError('native rejected');
      await controller.update(target);
      expect(controller.settings, const CrossfadeSettings());
      expect(controller.errorMessage, contains('未能确认'));
      expect(saved, isEmpty);
      backend.onApply = null;
      await controller.retry();
      expect(controller.settings, target);
      expect(saved, [target]);
      expect(controller.errorMessage, isNull);
      await controller.close();
    },
  );

  test(
    'setter acknowledgement with wrong readback is not published or saved',
    () async {
      final backend = _Backend()..acknowledgeWithoutApplying = true;
      final saved = <CrossfadeSettings>[];
      final controller = CrossfadeController(
        backend: backend,
        saveSettings: (value) async => saved.add(value),
      );
      await controller.update(const CrossfadeSettings(enabled: true));
      expect(controller.settings.enabled, isFalse);
      expect(controller.errorMessage, contains('未能确认'));
      expect(saved, isEmpty);
      await controller.close();
    },
  );

  test(
    'failed persistence keeps applied setting with an explicit error',
    () async {
      final backend = _Backend();
      final saved = <CrossfadeSettings>[];
      var fail = true;
      final controller = CrossfadeController(
        backend: backend,
        saveSettings: (value) async {
          if (fail) throw StateError('disk unavailable');
          saved.add(value);
        },
      );
      const target = CrossfadeSettings(enabled: true);
      await controller.update(target);
      expect(controller.settings, target);
      expect(controller.errorMessage, contains('已生效，但未能保存'));
      expect(saved, isEmpty);
      fail = false;
      await controller.retry();
      expect(saved, [target]);
      expect(controller.errorMessage, isNull);
      await controller.close();
    },
  );

  test(
    'custom application owns startup and updates with backend readback',
    () async {
      final backend = _Backend();
      final applications = <CrossfadeSettings>[];
      final saved = <CrossfadeSettings>[];
      const restored = CrossfadeSettings(
        enabled: true,
        duration: Duration(seconds: 5),
      );
      final controller = CrossfadeController(
        backend: backend,
        initialSettings: restored,
        applySettings: (target) async {
          applications.add(target);
          backend.crossfadeSettings = target;
        },
        saveSettings: (target) async => saved.add(target),
      );
      await controller.initialize();
      expect(controller.settings, restored);
      expect(applications, [restored]);
      expect(saved, isEmpty);
      const updated = CrossfadeSettings(duration: Duration(seconds: 8));
      await controller.update(updated);
      expect(controller.settings, updated);
      expect(applications, [restored, updated]);
      expect(saved, [updated]);
      expect(backend.applied, isEmpty);
      await controller.close();
    },
  );

  test(
    'custom application rejection never falls back or publishes or saves',
    () async {
      final backend = _Backend();
      final saved = <CrossfadeSettings>[];
      var reject = true;
      var applications = 0;
      final controller = CrossfadeController(
        backend: backend,
        applySettings: (target) async {
          applications++;
          if (reject) throw StateError('coordinator cancelled application');
          backend.crossfadeSettings = target;
        },
        saveSettings: (target) async => saved.add(target),
      );
      const updated = CrossfadeSettings(enabled: true);
      await controller.update(updated);
      expect(applications, 1);
      expect(backend.applied, isEmpty);
      expect(controller.settings, const CrossfadeSettings());
      expect(controller.errorMessage, contains('未能确认'));
      expect(saved, isEmpty);
      reject = false;
      await controller.retry();
      expect(applications, 2);
      expect(controller.settings, updated);
      expect(controller.errorMessage, isNull);
      expect(saved, [updated]);
      expect(backend.applied, isEmpty);
      await controller.close();
    },
  );

  test(
    'custom application acknowledgement still requires backend readback',
    () async {
      final backend = _Backend();
      final saved = <CrossfadeSettings>[];
      var applications = 0;
      final controller = CrossfadeController(
        backend: backend,
        applySettings: (_) async => applications++,
        saveSettings: (target) async => saved.add(target),
      );
      await controller.update(const CrossfadeSettings(enabled: true));
      expect(applications, 1);
      expect(backend.applied, isEmpty);
      expect(controller.settings.enabled, isFalse);
      expect(controller.errorMessage, contains('未能确认'));
      expect(saved, isEmpty);
      await controller.close();
    },
  );

  test('close drains persistence and ignores subsequent requests', () async {
    final entered = Completer<void>();
    final release = Completer<void>();
    final backend = _Backend();
    final saved = <CrossfadeSettings>[];
    final controller = CrossfadeController(
      backend: backend,
      saveSettings: (value) async {
        entered.complete();
        await release.future;
        saved.add(value);
      },
    );
    const target = CrossfadeSettings(enabled: true);
    final updating = controller.update(target);
    await entered.future;
    var closed = false;
    final closing = controller.close().then((_) => closed = true);
    await controller.update(const CrossfadeSettings());
    await controller.retry();
    await Future<void>.delayed(Duration.zero);
    expect(closed, isFalse);
    release.complete();
    await updating;
    await closing;
    expect(saved, [target]);
    expect(backend.applied, [target]);
  });

  test(
    'explicit update before initialization supersedes saved startup setting',
    () async {
      final backend = _Backend();
      final controller = CrossfadeController(
        backend: backend,
        initialSettings: const CrossfadeSettings(enabled: true),
      );
      const target = CrossfadeSettings(duration: Duration(seconds: 6));
      await controller.update(target);
      await controller.initialize();
      expect(backend.applied, [target]);
      expect(controller.settings, target);
      await controller.close();
    },
  );

  test(
    'invalid requests do not mutate native state or poison later requests',
    () async {
      final backend = _Backend();
      final controller = CrossfadeController(backend: backend);
      expect(
        () => controller.update(
          const CrossfadeSettings(enabled: true, duration: Duration.zero),
        ),
        throwsArgumentError,
      );
      expect(backend.applied, isEmpty);
      expect(controller.busy, isFalse);
      await controller.update(const CrossfadeSettings(enabled: true));
      expect(controller.settings.enabled, isTrue);
      await controller.close();
    },
  );
}
