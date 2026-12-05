import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/features/playback/domain/equalizer_settings.dart';
import 'package:tuneberth/features/playback/presentation/equalizer_controller.dart';

class _Backend implements AudioEqualizerBackend {
  final applied = <EqualizerSettings>[];
  Future<void> Function(EqualizerSettings)? onApply;

  @override
  Future<void> apply(EqualizerSettings settings) async {
    await onApply?.call(settings);
    applied.add(settings);
  }
}

final class _HealthBackend extends _Backend implements AudioEqualizerHealth {
  _HealthBackend({Future<void> Function()? onCancel}) {
    events = StreamController<void>(sync: true, onCancel: onCancel);
  }

  late final StreamController<void> events;

  @override
  Stream<void> get failures => events.stream;

  void fail() => events.add(null);
}

void main() {
  group('EqualizerSettings', () {
    test('defaults disabled and flat with immutable ten-band values', () {
      final settings = EqualizerSettings();
      expect(settings.enabled, isFalse);
      expect(settings.gains, List<double>.filled(10, 0));
      expect(settings.preampDb, 0);
      expect(settings.effectivePreampDb, 0);
      expect(settings.preset, EqualizerPreset.flat);
      expect(() => settings.gains[0] = 12, throwsUnsupportedError);
      expect(EqualizerSettings.frequenciesHz, [
        31,
        63,
        125,
        250,
        500,
        1000,
        2000,
        4000,
        8000,
        16000,
      ]);
    });

    test('clamps finite values and neutralizes non-finite input', () {
      final values = <double>[
        -99,
        99,
        double.nan,
        double.infinity,
        double.negativeInfinity,
        0,
        1,
        -1,
        0,
        0,
      ];
      final settings = EqualizerSettings(preampDb: 99, gains: values);
      values[0] = 4;
      expect(settings.gains, [-12, 12, 0, 0, 0, 0, 1, -1, 0, 0]);
      expect(settings.preampDb, 0);
      expect(settings.copyWith(preampDb: -99).preampDb, -12);
      expect(settings.copyWith(preampDb: double.nan).preampDb, 0);
      expect(() => EqualizerSettings(gains: [0]), throwsArgumentError);
      expect(() => settings.withBand(-1, 0), throwsRangeError);
      expect(() => settings.withBand(10, 0), throwsRangeError);
    });

    test('headroom reserves sum of boosts plus manual attenuation', () {
      final settings = EqualizerSettings(preampDb: -3)
          .withBand(0, 4)
          .withBand(1, 6)
          .withBand(2, -8);
      expect(settings.effectivePreampDb, -13);
      expect(settings.withBand(0, -4).effectivePreampDb, -9);
    });

    test('preset recognition, custom curve, reset preserve enable state', () {
      var settings = EqualizerSettings(enabled: true, preampDb: -2);
      for (final preset in EqualizerPreset.values) {
        settings = settings.applyPreset(preset);
        expect(settings.preset, preset);
        expect(settings.enabled, isTrue);
        expect(settings.preampDb, -2);
      }
      settings = settings.withBand(5, 1.5);
      expect(settings.preset, isNull);
      expect(settings.reset(), EqualizerSettings(enabled: true));
    });

    test('codec round trips only known bounded settings', () {
      final settings = EqualizerSettings(
        enabled: true,
        preampDb: -2.5,
      ).applyPreset(EqualizerPreset.vocal);
      final decoded = EqualizerSettings.tryDecode(settings.encode());
      expect(decoded, settings);
      expect(decoded.hashCode, settings.hashCode);
      expect(settings.copyWith(enabled: false), isNot(settings));
      final json = jsonDecode(settings.encode()) as Map<String, dynamic>;
      json['preampDb'] = -999;
      json['gains'] = List.filled(10, 999);
      expect(EqualizerSettings.tryDecode(jsonEncode(json)).preampDb, -12);
      expect(
        EqualizerSettings.tryDecode(jsonEncode(json)).gains,
        List.filled(10, 12),
      );
    });

    test('malformed persisted data always becomes disabled flat', () {
      final invalid = <String?>[
        null,
        '',
        'not json',
        '[]',
        '{}',
        'null',
        ' ' * 4097,
        '{"version":2,"enabled":true,"preampDb":0,"gains":[]}',
        '{"version":1,"enabled":1,"preampDb":0,"gains":[]}',
        '{"version":1,"enabled":true,"preampDb":0,"gains":[0]}',
        jsonEncode({
          'version': 1,
          'enabled': true,
          'preampDb': '0',
          'gains': List.filled(10, 0),
        }),
        jsonEncode({
          'version': 1,
          'enabled': true,
          'preampDb': 0,
          'gains': [...List.filled(9, 0), '0'],
        }),
        '{"version":1,"enabled":true,"preampDb":1e999,"gains":[0,0,0,0,0,0,0,0,0,0]}',
        '{"version":1,"enabled":true,"preampDb":0,"gains":[1e999,0,0,0,0,0,0,0,0,0]}',
      ];
      for (final value in invalid) {
        expect(EqualizerSettings.tryDecode(value), EqualizerSettings());
      }
    });
  });

  group('EqualizerController', () {
    test(
      'initialization applies saved settings once without rewriting them',
      () async {
        final backend = _Backend();
        final saved = <EqualizerSettings>[];
        final initial = EqualizerSettings(enabled: true)
            .applyPreset(EqualizerPreset.vocal);
        final controller = EqualizerController(
          backend: backend,
          initialSettings: initial,
          saveSettings: (value) async => saved.add(value),
        );
        expect(controller.settings.enabled, isFalse);
        await controller.initialize();
        await controller.initialize();
        expect(controller.settings, initial);
        expect(backend.applied, [initial]);
        expect(saved, isEmpty);
        expect(controller.busy, isFalse);
        await controller.close();
      },
    );

    test('unsupported engine never applies or saves a curve', () async {
      var saves = 0;
      final controller = EqualizerController(
        initialSettings: EqualizerSettings(enabled: true),
        saveSettings: (_) async => saves++,
      );
      await controller.initialize();
      await controller.update(EqualizerSettings(enabled: true));
      expect(controller.supported, isFalse);
      expect(controller.settings.enabled, isFalse);
      expect(controller.errorMessage, contains('不支持'));
      expect(saves, 0);
      await controller.close();
    });

    test('rapid queued edits coalesce without late settings winning', () async {
      final backend = _Backend();
      final entered = Completer<void>();
      final release = Completer<void>();
      var calls = 0;
      backend.onApply = (_) async {
        if (calls++ == 0) {
          entered.complete();
          await release.future;
        }
      };
      final saved = <EqualizerSettings>[];
      final controller = EqualizerController(
        backend: backend,
        saveSettings: (value) async => saved.add(value),
      );
      final first = EqualizerSettings(enabled: true).withBand(0, 1);
      final second = first.withBand(0, 2);
      final last = first.withBand(0, 3);
      final pendingFirst = controller.update(first);
      await entered.future;
      final pendingSecond = controller.update(second);
      final pendingLast = controller.update(last);
      expect(controller.busy, isTrue);
      expect(controller.settings.enabled, isFalse);
      release.complete();
      await Future.wait([pendingFirst, pendingSecond, pendingLast]);
      expect(backend.applied, [first, last]);
      expect(saved, [first, last]);
      expect(controller.settings, last);
      expect(controller.busy, isFalse);
      await controller.close();
    });

    test('failed saved initialization stays disabled and can retry', () async {
      final backend = _Backend()
        ..onApply = (_) async => throw StateError('native failure');
      final initial = EqualizerSettings(enabled: true)
          .applyPreset(EqualizerPreset.bassBoost);
      final controller = EqualizerController(
        backend: backend,
        initialSettings: initial,
      );
      await controller.initialize();
      expect(controller.settings.enabled, isFalse);
      expect(controller.errorMessage, contains('未能生效'));
      backend.onApply = null;
      await controller.retry();
      expect(controller.settings, initial);
      expect(controller.errorMessage, isNull);
      await controller.close();
    });

    test(
      'native failure preserves applied settings; disabling recovers',
      () async {
        final backend = _Backend();
        final saved = <EqualizerSettings>[];
        final controller = EqualizerController(
          backend: backend,
          saveSettings: (value) async => saved.add(value),
        );
        final initial = EqualizerSettings(enabled: true).withBand(0, 4);
        await controller.update(initial);
        backend.onApply = (settings) async {
          if (settings.enabled) throw StateError('bad filter');
        };
        await controller.update(initial.withBand(0, 6));
        expect(controller.settings, initial);
        expect(saved, [initial]);
        expect(controller.errorMessage, isNotNull);
        await controller.update(initial.copyWith(enabled: false));
        expect(controller.settings.enabled, isFalse);
        expect(controller.errorMessage, isNull);
        expect(saved.last.enabled, isFalse);
        await controller.close();
      },
    );

    test(
      'save failure publishes audible settings and supports retry',
      () async {
        final backend = _Backend();
        var failSave = true;
        final saved = <EqualizerSettings>[];
        final controller = EqualizerController(
          backend: backend,
          saveSettings: (value) async {
            if (failSave) throw StateError('storage full');
            saved.add(value);
          },
        );
        final value = EqualizerSettings(enabled: true).withBand(1, 2);
        await controller.update(value);
        expect(controller.settings, value);
        expect(controller.errorMessage, contains('音效已生效'));
        expect(saved, isEmpty);
        failSave = false;
        await controller.retry();
        expect(saved, [value]);
        expect(controller.errorMessage, isNull);
        await controller.close();
      },
    );

    test(
      'update before initialize is never overwritten by old saved curve',
      () async {
        final backend = _Backend();
        final controller = EqualizerController(
          backend: backend,
          initialSettings: EqualizerSettings(enabled: true).withBand(0, 4),
        );
        final update = EqualizerSettings(enabled: true).withBand(0, 1);
        await controller.update(update);
        await controller.initialize();
        expect(backend.applied, [update]);
        expect(controller.settings, update);
        await controller.close();
      },
    );

    test(
      'close drains requests and rejects further updates without notifications',
      () async {
        final backend = _Backend();
        final entered = Completer<void>();
        final release = Completer<void>();
        backend.onApply = (_) async {
          entered.complete();
          await release.future;
        };
        var saved = false;
        var notifications = 0;
        final controller = EqualizerController(
          backend: backend,
          saveSettings: (_) async => saved = true,
        )..addListener(() => notifications++);
        final pending = controller.update(EqualizerSettings(enabled: true));
        await entered.future;
        final closing = controller.close();
        await controller.update(EqualizerSettings());
        release.complete();
        await pending;
        await closing;
        expect(saved, isTrue);
        expect(backend.applied.single.enabled, isTrue);
        final finalCount = notifications;
        await controller.retry();
        await controller.initialize();
        await controller.close();
        controller.dispose();
        expect(notifications, finalCount);
      },
    );

    test(
      'synchronous dispose while applying does not notify a dead notifier',
      () async {
        final backend = _Backend();
        final release = Completer<void>();
        backend.onApply = (_) => release.future;
        var notifications = 0;
        final controller = EqualizerController(backend: backend)
          ..addListener(() => notifications++);
        final pending = controller.update(EqualizerSettings(enabled: true));
        await Future<void>.delayed(Duration.zero);
        controller.dispose();
        final count = notifications;
        release.complete();
        await pending;
        expect(notifications, count);
        await controller.close();
      },
    );

    test(
      'native failure after application remains unknown until successful retry',
      () async {
        final backend = _HealthBackend();
        final value = EqualizerSettings(enabled: true).withBand(0, 2);
        final controller = EqualizerController(backend: backend);
        await controller.update(value);
        backend.fail();
        expect(controller.errorMessage, '音效状态未确认，请关闭音效或重试');
        expect(controller.settings, value);
        backend.onApply = (_) async => throw StateError('retry failed');
        await controller.retry();
        expect(controller.errorMessage, '音效状态未确认，请关闭音效或重试');
        backend.onApply = null;
        await controller.retry();
        expect(controller.errorMessage, isNull);
        expect(controller.settings, value);
        await controller.close();
        await backend.events.close();
      },
    );

    test(
      'health event during apply cannot be cleared by its completion',
      () async {
        final backend = _HealthBackend();
        final entered = Completer<void>();
        final release = Completer<void>();
        backend.onApply = (_) async {
          entered.complete();
          await release.future;
        };
        final controller = EqualizerController(backend: backend);
        final value = EqualizerSettings(enabled: true).withBand(0, 2);
        final pending = controller.update(value);
        await entered.future;
        backend.fail();
        release.complete();
        await pending;
        expect(controller.settings, value);
        expect(controller.errorMessage, '音效状态未确认，请关闭音效或重试');
        backend.onApply = null;
        await controller.update(value.copyWith(enabled: false));
        expect(controller.settings.enabled, isFalse);
        expect(controller.errorMessage, isNull);
        await controller.close();
        await backend.events.close();
      },
    );

    test(
      'health event during persistence outranks a later save failure',
      () async {
        final backend = _HealthBackend();
        final saving = Completer<void>();
        final release = Completer<void>();
        final controller = EqualizerController(
          backend: backend,
          saveSettings: (_) async {
            saving.complete();
            await release.future;
            throw StateError('storage failed');
          },
        );
        final pending = controller.update(EqualizerSettings(enabled: true));
        await saving.future;
        backend.fail();
        release.complete();
        await pending;
        expect(controller.errorMessage, '音效状态未确认，请关闭音效或重试');
        await controller.close();
        await backend.events.close();
      },
    );

    test(
      'rollback uncertainty uses unknown state message and disable can recover',
      () async {
        final backend = _Backend()
          ..onApply = (_) async => throw const EqualizerStateUnknownException();
        final controller = EqualizerController(backend: backend);
        await controller.update(EqualizerSettings(enabled: true));
        expect(controller.errorMessage, '音效状态未确认，请关闭音效或重试');
        expect(controller.settings.enabled, isFalse);
        backend.onApply = null;
        await controller.update(EqualizerSettings());
        expect(controller.errorMessage, isNull);
        await controller.close();
      },
    );

    test(
      'newest queued request can recover a health failure in previous apply',
      () async {
        final backend = _HealthBackend();
        final entered = Completer<void>();
        final release = Completer<void>();
        var calls = 0;
        backend.onApply = (_) async {
          if (calls++ == 0) {
            entered.complete();
            await release.future;
          }
        };
        final controller = EqualizerController(backend: backend);
        final first = controller.update(EqualizerSettings(enabled: true));
        await entered.future;
        final latest = controller.update(EqualizerSettings());
        backend.fail();
        release.complete();
        await Future.wait([first, latest]);
        expect(controller.settings.enabled, isFalse);
        expect(controller.errorMessage, isNull);
        expect(backend.applied.map((value) => value.enabled), [true, false]);
        await controller.close();
        await backend.events.close();
      },
    );

    test(
      'close awaits health subscription cancellation and leaves no listener',
      () async {
        final cancelling = Completer<void>();
        final release = Completer<void>();
        final backend = _HealthBackend(
          onCancel: () async {
            cancelling.complete();
            await release.future;
          },
        );
        var notifications = 0;
        final controller = EqualizerController(backend: backend)
          ..addListener(() => notifications++);
        await controller.initialize();
        expect(backend.events.hasListener, isTrue);
        var closed = false;
        final closing = controller.close().then((_) => closed = true);
        await cancelling.future;
        expect(closed, isFalse);
        release.complete();
        await closing;
        expect(backend.events.hasListener, isFalse);
        final count = notifications;
        backend.fail();
        expect(notifications, count);
        await backend.events.close();
      },
    );

    test(
      'synchronous dispose detaches native health without notifying',
      () async {
        final backend = _HealthBackend();
        var notifications = 0;
        final controller = EqualizerController(backend: backend)
          ..addListener(() => notifications++);
        await controller.initialize();
        controller.dispose();
        final count = notifications;
        backend.fail();
        expect(notifications, count);
        await controller.close();
        expect(backend.events.hasListener, isFalse);
        await backend.events.close();
      },
    );

    test(
      'health adapter stream errors are consumed as unknown native state',
      () async {
        final backend = _HealthBackend();
        final controller = EqualizerController(backend: backend);
        await controller.initialize();
        backend.events.addError(StateError('health adapter failed'));
        expect(controller.errorMessage, '音效状态未确认，请关闭音效或重试');
        await controller.close();
        await backend.events.close();
      },
    );
  });
}
