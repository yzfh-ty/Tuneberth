import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
// Fault injection for the platform acknowledgement of the direct dependency.
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:tuneberth/core/storage/app_preferences.dart';
import 'package:tuneberth/features/playback/domain/crossfade_control.dart';

final class _FailingStore extends InMemorySharedPreferencesStore {
  _FailingStore() : super.empty();
  bool failWrites = false;
  bool throwWrites = false;

  @override
  Future<bool> setValue(String valueType, String key, Object value) {
    if (key.endsWith('tuneberth.playback.crossfade')) {
      if (throwWrites) throw StateError('platform write failed');
      if (failWrites) return Future.value(false);
    }
    return super.setValue(valueType, key, value);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('defaults are disabled with four second overlap', () async {
    final preferences = await AppPreferences.load();
    expect(preferences.crossfade.enabled, isFalse);
    expect(preferences.crossfade.duration, const Duration(seconds: 4));
  });

  test('versioned codec round trips exact duration and value equality', () {
    const settings = CrossfadeSettings(
      enabled: true,
      duration: Duration(microseconds: 4567891),
    );
    final roundTrip = CrossfadeSettings.tryDecode(settings.encode());
    expect(roundTrip, settings);
    expect(roundTrip.hashCode, settings.hashCode);
    expect(settings.copyWith(), settings);
    expect(settings.copyWith(enabled: false).duration, settings.duration);
    expect(
      settings.copyWith(duration: const Duration(seconds: 12)).enabled,
      isTrue,
    );
  });

  test('malformed incomplete mistyped and future records fail closed', () {
    final valid = <String, Object>{
      'version': 1,
      'enabled': true,
      'durationMicroseconds': 4000000,
    };
    final invalid = <String?>[
      null,
      '',
      'invalid',
      'null',
      '[]',
      '{}',
      'x' * 4097,
    ];
    for (final change in <Map<String, Object>>[
      {'version': 2},
      {'version': 1.0},
      {'version': '1'},
      {'enabled': 'true'},
      {'enabled': 1},
      {'durationMicroseconds': '4000000'},
      {'durationMicroseconds': 4000000.0},
      {'durationMicroseconds': 0},
      {'durationMicroseconds': -1},
      {'durationMicroseconds': 12000001},
    ]) {
      invalid.add(jsonEncode({...valid, ...change}));
    }
    for (final key in valid.keys) {
      invalid.add(jsonEncode(Map<String, Object>.of(valid)..remove(key)));
    }
    for (final value in invalid) {
      expect(
        CrossfadeSettings.tryDecode(value),
        const CrossfadeSettings(),
        reason: '$value',
      );
    }
  });

  test(
    'preferences reconstruct exact duration and preserve it when disabled',
    () async {
      final prefs = await AppPreferences.load();
      const settings = CrossfadeSettings(
        enabled: true,
        duration: Duration(milliseconds: 6500),
      );
      await prefs.setCrossfade(settings);
      final raw = await SharedPreferences.getInstance();
      await raw.reload();
      final restored = AppPreferences.fromSharedPreferences(raw);
      expect(restored.crossfade, settings);
      await restored.setCrossfade(settings.copyWith(enabled: false));
      expect((await AppPreferences.load()).crossfade.enabled, isFalse);
      expect(
        (await AppPreferences.load()).crossfade.duration,
        settings.duration,
      );
    },
  );

  test(
    'mistyped storage and malformed JSON return disabled defaults',
    () async {
      final raw = await SharedPreferences.getInstance();
      final prefs = AppPreferences.fromSharedPreferences(raw);
      await raw.setInt('tuneberth.playback.crossfade', 1);
      expect(prefs.crossfade, const CrossfadeSettings());
      await raw.setString('tuneberth.playback.crossfade', '{invalid');
      expect(prefs.crossfade, const CrossfadeSettings());
    },
  );

  test(
    'failed platform acknowledgements restore cached durable value',
    () async {
      final store = _FailingStore();
      SharedPreferencesStorePlatform.instance = store;
      final prefs = await AppPreferences.load();
      const saved = CrossfadeSettings(
        enabled: true,
        duration: Duration(seconds: 3),
      );
      await prefs.setCrossfade(saved);
      store.failWrites = true;
      await expectLater(
        prefs.setCrossfade(saved.copyWith(enabled: false)),
        throwsStateError,
      );
      expect(prefs.crossfade, saved);
      store.failWrites = false;
      store.throwWrites = true;
      await expectLater(
        prefs.setCrossfade(
          saved.copyWith(duration: const Duration(seconds: 10)),
        ),
        throwsStateError,
      );
      expect(prefs.crossfade, saved);
    },
  );

  test('invalid settings never overwrite a valid preference record', () async {
    final prefs = await AppPreferences.load();
    const saved = CrossfadeSettings(enabled: true);
    await prefs.setCrossfade(saved);
    for (final duration in [
      Duration.zero,
      const Duration(microseconds: -1),
      const Duration(microseconds: 12000001),
    ]) {
      await expectLater(
        prefs.setCrossfade(
          CrossfadeSettings(enabled: true, duration: duration),
        ),
        throwsArgumentError,
      );
      expect(prefs.crossfade, saved);
    }
    await prefs.setCrossfade(
      const CrossfadeSettings(duration: Duration(seconds: 12)),
    );
    expect(prefs.crossfade.duration, const Duration(seconds: 12));
  });
}
