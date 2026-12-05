import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/features/playback/domain/replay_gain_settings.dart';

void main() {
  test('ReplayGain defaults off, neutral and peak-protected', () {
    final settings = ReplayGainSettings();
    expect(settings.mode, ReplayGainMode.off);
    expect(settings.preampDb, 0);
    expect(settings.fallbackDb, 0);
    expect(settings.preventClipping, isTrue);
  });

  test('finite gains are bounded and nonfinite gains neutralized', () {
    expect(ReplayGainSettings(preampDb: 99).preampDb, 12);
    expect(ReplayGainSettings(preampDb: -99).preampDb, -12);
    expect(ReplayGainSettings(fallbackDb: -99).fallbackDb, -12);
    expect(ReplayGainSettings(fallbackDb: 99).fallbackDb, 0);
    for (final value in [
      double.nan,
      double.infinity,
      double.negativeInfinity,
    ]) {
      final settings = ReplayGainSettings(preampDb: value, fallbackDb: value);
      expect(settings.preampDb, 0);
      expect(settings.fallbackDb, 0);
      expect(() => settings.encode(), returnsNormally);
    }
  });

  test('copy equality and versioned codec retain independent controls', () {
    final settings = ReplayGainSettings(
      mode: ReplayGainMode.album,
      preampDb: 2.5,
      fallbackDb: -6,
      preventClipping: false,
    );
    expect(ReplayGainSettings.tryDecode(settings.encode()), settings);
    expect(
      ReplayGainSettings.tryDecode(settings.encode()).hashCode,
      settings.hashCode,
    );
    expect(settings.copyWith(), settings);
    expect(settings.copyWith(mode: ReplayGainMode.track), isNot(settings));
    expect(settings.copyWith(preampDb: -2), isNot(settings));
    expect(settings.copyWith(fallbackDb: -2), isNot(settings));
    expect(settings.copyWith(preventClipping: true), isNot(settings));
    final off = settings.copyWith(mode: ReplayGainMode.off);
    expect(off.preampDb, 2.5);
    expect(off.fallbackDb, -6);
    final json = jsonDecode(settings.encode()) as Map<String, dynamic>;
    json['preampDb'] = -999;
    json['fallbackDb'] = 999;
    final bounded = ReplayGainSettings.tryDecode(jsonEncode(json));
    expect(bounded.preampDb, -12);
    expect(bounded.fallbackDb, 0);
  });

  test('malformed mistyped incomplete and future settings fail closed', () {
    final valid = <String, Object>{
      'version': 1,
      'mode': 'track',
      'preampDb': 0,
      'fallbackDb': -3,
      'preventClipping': true,
    };
    final invalid = <String?>[
      null,
      '',
      'not json',
      'null',
      '[]',
      '{}',
      'x' * 4097,
      '{"version":1,"mode":"track","preampDb":1e999,"fallbackDb":0,"preventClipping":true}',
      '{"version":1,"mode":"track","preampDb":0,"fallbackDb":-1e999,"preventClipping":true}',
    ];
    for (final change in <Map<String, Object>>[
      {'version': 2},
      {'version': 1.0},
      {'version': '1'},
      {'mode': 'future'},
      {'mode': 1},
      {'preampDb': '0'},
      {'fallbackDb': false},
      {'preventClipping': 1},
    ]) {
      invalid.add(jsonEncode({...valid, ...change}));
    }
    for (final key in valid.keys) {
      invalid.add(jsonEncode(Map<String, Object>.of(valid)..remove(key)));
    }
    for (final value in invalid) {
      expect(
        ReplayGainSettings.tryDecode(value),
        ReplayGainSettings(),
        reason: '$value',
      );
    }
  });
}
