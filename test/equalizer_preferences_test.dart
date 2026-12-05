import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tuneberth/app/app_dependencies.dart';
import 'package:tuneberth/core/storage/app_preferences.dart';
import 'package:tuneberth/features/playback/data/media_kit_playback_engine.dart';
import 'package:tuneberth/features/playback/domain/equalizer_settings.dart';

final class _Backend implements AudioEqualizerBackend {
  final applied = <EqualizerSettings>[];
  Future<void> Function(EqualizerSettings)? onApply;

  @override
  Future<void> apply(EqualizerSettings settings) async {
    await onApply?.call(settings);
    applied.add(settings);
  }
}

final class _Engine extends NoopPlaybackEngine {
  bool disposed = false;

  @override
  Future<void> dispose() async {
    disposed = true;
    await super.dispose();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() => SharedPreferences.setMockInitialValues({}));

  test(
    'preferences round trip curve and disable state through reconstruction',
    () async {
      final preferences = await AppPreferences.load();
      expect(preferences.equalizer, EqualizerSettings());
      final enabled = EqualizerSettings(
        enabled: true,
        preampDb: -2,
      ).applyPreset(EqualizerPreset.rock).withBand(0, 2.5);
      await preferences.setEqualizer(enabled);
      final raw = await SharedPreferences.getInstance();
      await raw.reload();
      final restored = AppPreferences.fromSharedPreferences(raw);
      expect(restored.equalizer, enabled);
      await restored.setEqualizer(enabled.copyWith(enabled: false));
      expect((await AppPreferences.load()).equalizer.enabled, isFalse);
      expect((await AppPreferences.load()).equalizer.gains, enabled.gains);
    },
  );

  test(
    'malformed preference JSON falls back to a disabled flat curve',
    () async {
      final raw = await SharedPreferences.getInstance();
      final preferences = AppPreferences.fromSharedPreferences(raw);
      for (final malformed in [
        '{not valid',
        '{}',
        '{"version":1,"enabled":true,"preampDb":0,"gains":[0]}',
        'x' * 4097,
      ]) {
        await raw.setString('tuneberth.playback.equalizer', malformed);
        expect(preferences.equalizer, EqualizerSettings());
      }
    },
  );

  test('wrong preference storage type falls back safely', () async {
    final raw = await SharedPreferences.getInstance();
    await raw.setInt('tuneberth.playback.equalizer', 123);
    final preferences = AppPreferences.fromSharedPreferences(raw);
    expect(preferences.equalizer, EqualizerSettings());
  });

  test(
    'dependency injection applies saved curve, saves updates and restores it',
    () async {
      final preferences = await AppPreferences.load();
      final saved = EqualizerSettings(enabled: true)
          .applyPreset(EqualizerPreset.vocal);
      await preferences.setEqualizer(saved);
      final backend = _Backend();
      final dependencies = AppDependencies.createInMemory(
        preferences: preferences,
        equalizerBackend: backend,
      );
      final equalizer = dependencies.equalizer!;
      await equalizer.initialize();
      expect(backend.applied, [saved]);
      expect(equalizer.settings, saved);
      final updated = saved.withBand(9, -3).copyWith(preampDb: -2);
      await equalizer.update(updated);
      expect(preferences.equalizer, updated);
      await dependencies.dispose();

      final restoredBackend = _Backend();
      final rebuilt = AppDependencies.createInMemory(
        preferences: await AppPreferences.load(),
        equalizerBackend: restoredBackend,
      );
      await rebuilt.equalizer!.initialize();
      expect(restoredBackend.applied, [updated]);
      expect(rebuilt.equalizer!.settings, updated);
      await rebuilt.dispose();
      await rebuilt.equalizer!.update(EqualizerSettings());
      expect(restoredBackend.applied, [updated]);
    },
  );

  test(
    'dependency disposal waits for latest audio mutation and persistence',
    () async {
      final preferences = await AppPreferences.load();
      final entered = Completer<void>();
      final release = Completer<void>();
      final backend = _Backend()
        ..onApply = (_) async {
          entered.complete();
          await release.future;
        };
      final engine = _Engine();
      final dependencies = AppDependencies.createInMemory(
        preferences: preferences,
        playbackEngine: engine,
        equalizerBackend: backend,
      );
      final value = EqualizerSettings(enabled: true).withBand(3, 1);
      final updating = dependencies.equalizer!.update(value);
      await entered.future;
      final closing = dependencies.dispose();
      await Future<void>.delayed(Duration.zero);
      expect(engine.disposed, isFalse);
      release.complete();
      await updating;
      await closing;
      expect(engine.disposed, isTrue);
      expect(preferences.equalizer, value);
    },
  );

  test(
    'failed restored curve does not prevent rest of dependency cleanup',
    () async {
      final preferences = await AppPreferences.load();
      await preferences.setEqualizer(EqualizerSettings(enabled: true));
      final backend = _Backend()
        ..onApply = (_) async => throw StateError('Unsupported native filter');
      final engine = _Engine();
      final dependencies = AppDependencies.createInMemory(
        preferences: preferences,
        playbackEngine: engine,
        equalizerBackend: backend,
      );
      await dependencies.equalizer!.initialize();
      expect(dependencies.equalizer!.settings.enabled, isFalse);
      expect(dependencies.equalizer!.errorMessage, isNotNull);
      await dependencies.dispose();
      expect(engine.disposed, isTrue);
      expect(preferences.equalizer.enabled, isTrue);
    },
  );
}
