import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/features/playback/domain/replay_gain_settings.dart';
import 'package:tuneberth/features/playback/presentation/replay_gain_controller.dart';

final class _Backend implements AudioReplayGainBackend {
  final applied = <ReplayGainSettings>[];
  Future<void> Function(ReplayGainSettings)? onApply;
  @override
  Future<void> apply(ReplayGainSettings settings) async {
    await onApply?.call(settings);
    applied.add(settings);
  }
}

void main() {
  test(
    'initialization verifies restored settings once without saving or optimism',
    () async {
      final backend = _Backend();
      final saved = <ReplayGainSettings>[];
      final initial = ReplayGainSettings(
        mode: ReplayGainMode.album,
        preampDb: -2,
        fallbackDb: -3,
      );
      final entered = Completer<void>();
      final release = Completer<void>();
      backend.onApply = (_) async {
        entered.complete();
        await release.future;
      };
      final controller = ReplayGainController(
        backend: backend,
        initialSettings: initial,
        saveSettings: (value) async => saved.add(value),
      );
      final pending = controller.initialize();
      await entered.future;
      expect(controller.supported, isTrue);
      expect(controller.busy, isTrue);
      expect(controller.settings.mode, ReplayGainMode.off);
      release.complete();
      await pending;
      await controller.initialize();
      expect(backend.applied, [initial]);
      expect(controller.settings, initial);
      expect(controller.busy, isFalse);
      expect(saved, isEmpty);
      await controller.close();
    },
  );

  test(
    'unsupported backend never publishes or persists an enabled mode',
    () async {
      var saves = 0;
      final controller = ReplayGainController(
        saveSettings: (_) async => saves++,
      );
      await controller.update(ReplayGainSettings(mode: ReplayGainMode.track));
      expect(controller.supported, isFalse);
      expect(controller.settings.mode, ReplayGainMode.off);
      expect(controller.errorMessage, isNotNull);
      expect(saves, 0);
      await controller.close();
    },
  );

  test('rapid requests skip inaudible intermediate settings and keep persistence ordered', () async {
    final backend = _Backend();
    final entered = Completer<void>();
    final release = Completer<void>();
    var first = true;
    backend.onApply = (_) async {
      if (first) {
        first = false;
        entered.complete();
        await release.future;
      }
    };
    final saved = <ReplayGainSettings>[];
    final controller = ReplayGainController(
      backend: backend,
      saveSettings: (value) async => saved.add(value),
    );
    final track = ReplayGainSettings(mode: ReplayGainMode.track);
    final album = track.copyWith(mode: ReplayGainMode.album);
    final finalValue = album.copyWith(preampDb: -2);
    final one = controller.update(track);
    await entered.future;
    final two = controller.update(album);
    final three = controller.update(finalValue);
    expect(controller.settings.mode, ReplayGainMode.off);
    expect(saved, isEmpty);
    release.complete();
    await Future.wait([one, two, three]);
    expect(backend.applied, [track, finalValue]);
    expect(saved, [track, finalValue]);
    expect(controller.settings, finalValue);
    expect(controller.busy, isFalse);
    await controller.close();
  });

  test(
    'native failure retains verified values and retry uses rejected target',
    () async {
      final backend = _Backend();
      final saved = <ReplayGainSettings>[];
      final controller = ReplayGainController(
        backend: backend,
        saveSettings: (value) async => saved.add(value),
      );
      await controller.initialize();
      final target = ReplayGainSettings(
        mode: ReplayGainMode.track,
        preampDb: 2,
      );
      backend.onApply = (_) async => throw StateError('native failure');
      await controller.update(target);
      expect(controller.settings, ReplayGainSettings());
      expect(saved, isEmpty);
      expect(controller.errorMessage, isNotNull);
      backend.onApply = null;
      await controller.retry();
      expect(controller.settings, target);
      expect(saved, [target]);
      expect(controller.errorMessage, isNull);
      await controller.close();
    },
  );

  test('unknown state remains visible through rejected off and clears after verified off', () async {
    final backend = _Backend();
    final saved = <ReplayGainSettings>[];
    final controller = ReplayGainController(
      backend: backend,
      saveSettings: (value) async => saved.add(value),
    );
    await controller.initialize();
    backend.onApply = (_) async =>
        throw const ReplayGainStateUnknownException();
    await controller.update(ReplayGainSettings(mode: ReplayGainMode.track));
    expect(controller.errorMessage, contains('状态未确认'));
    expect(saved, isEmpty);
    backend.onApply = (_) async => throw StateError('off rejected');
    await controller.update(ReplayGainSettings());
    expect(controller.errorMessage, contains('状态未确认'));
    expect(saved, isEmpty);
    backend.onApply = null;
    await controller.update(ReplayGainSettings());
    expect(controller.settings.mode, ReplayGainMode.off);
    expect(controller.errorMessage, isNull);
    expect(saved, [ReplayGainSettings()]);
    await controller.close();
  });

  test(
    'failed save preserves audible state and retry can save it later',
    () async {
      var fail = true;
      final saved = <ReplayGainSettings>[];
      final backend = _Backend();
      final controller = ReplayGainController(
        backend: backend,
        saveSettings: (value) async {
          if (fail) throw StateError('disk failed');
          saved.add(value);
        },
      );
      final target = ReplayGainSettings(mode: ReplayGainMode.album);
      await controller.update(target);
      expect(controller.settings, target);
      expect(controller.errorMessage, contains('未能保存'));
      expect(saved, isEmpty);
      fail = false;
      await controller.retry();
      expect(saved, [target]);
      expect(controller.errorMessage, isNull);
      await controller.close();
    },
  );

  test(
    'close waits for persistence and rejects later queued application work',
    () async {
      final entered = Completer<void>();
      final release = Completer<void>();
      final backend = _Backend();
      final saved = <ReplayGainSettings>[];
      final controller = ReplayGainController(
        backend: backend,
        saveSettings: (value) async {
          entered.complete();
          await release.future;
          saved.add(value);
        },
      );
      final target = ReplayGainSettings(mode: ReplayGainMode.track);
      final setting = controller.update(target);
      await entered.future;
      var closed = false;
      final closing = controller.close().then((_) => closed = true);
      await controller.update(ReplayGainSettings());
      await controller.retry();
      await Future<void>.delayed(Duration.zero);
      expect(closed, isFalse);
      release.complete();
      await setting;
      await closing;
      expect(saved, [target]);
      expect(backend.applied, [target]);
    },
  );

  test(
    'explicit update before initialize supersedes saved startup value',
    () async {
      final backend = _Backend();
      final controller = ReplayGainController(
        backend: backend,
        initialSettings: ReplayGainSettings(mode: ReplayGainMode.album),
      );
      final target = ReplayGainSettings(mode: ReplayGainMode.track);
      await controller.update(target);
      await controller.initialize();
      expect(backend.applied, [target]);
      await controller.close();
    },
  );
}
