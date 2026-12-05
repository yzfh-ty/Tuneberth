import 'dart:convert';
import 'dart:math' as math;

/// Device-wide audio settings, independent of queue or temporary media URLs.
final class EqualizerSettings {
  factory EqualizerSettings({
    bool enabled = false,
    double preampDb = 0,
    List<double>? gains,
  }) {
    if (gains != null && gains.length != frequenciesHz.length) {
      throw ArgumentError.value(
        gains.length,
        'gains.length',
        'Expected 10 bands',
      );
    }
    return EqualizerSettings._(
      enabled: enabled,
      preampDb: _bounded(preampDb, -12, 0),
      gains: List.unmodifiable([
        for (final gain in gains ?? List<double>.filled(10, 0))
          _bounded(gain, -12, 12),
      ]),
    );
  }

  const EqualizerSettings._({
    required this.enabled,
    required this.preampDb,
    required this.gains,
  });

  static const frequenciesHz = <int>[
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
  ];

  static const frequencyLabels = <String>[
    '31 Hz',
    '63 Hz',
    '125 Hz',
    '250 Hz',
    '500 Hz',
    '1 kHz',
    '2 kHz',
    '4 kHz',
    '8 kHz',
    '16 kHz',
  ];

  final bool enabled;
  final double preampDb;
  final List<double> gains;

  /// Cascaded peaking filters may overlap. Reserve their total positive gain,
  /// rather than only the largest band boost, before applying manual preamp.
  double get effectivePreampDb =>
      preampDb - gains.fold<double>(0, (sum, gain) => sum + math.max(0, gain));

  EqualizerPreset? get preset {
    for (final preset in EqualizerPreset.values) {
      var matches = true;
      for (var i = 0; i < gains.length; i++) {
        if ((gains[i] - preset.gains[i]).abs() > 0.001) {
          matches = false;
          break;
        }
      }
      if (matches) return preset;
    }
    return null;
  }

  EqualizerSettings copyWith({
    bool? enabled,
    double? preampDb,
    List<double>? gains,
  }) => EqualizerSettings(
    enabled: enabled ?? this.enabled,
    preampDb: preampDb ?? this.preampDb,
    gains: gains ?? this.gains,
  );

  EqualizerSettings withBand(int index, double gainDb) {
    RangeError.checkValidIndex(index, gains, 'index');
    final next = List<double>.of(gains)..[index] = gainDb;
    return copyWith(gains: next);
  }

  EqualizerSettings applyPreset(EqualizerPreset preset) =>
      copyWith(gains: preset.gains);

  EqualizerSettings reset() => EqualizerSettings(enabled: enabled);

  String encode() => jsonEncode({
    'version': 1,
    'enabled': enabled,
    'preampDb': preampDb,
    'gains': gains,
  });

  /// Any malformed record becomes disabled and flat. Do not partially apply an
  /// unknown or truncated stored curve to the user's next playback session.
  static EqualizerSettings tryDecode(String? value) {
    if (value == null || value.isEmpty || value.length > 4096) {
      return EqualizerSettings();
    }
    try {
      final json = jsonDecode(value);
      if (json is! Map || json['version'] != 1 || json['enabled'] is! bool) {
        return EqualizerSettings();
      }
      final preamp = json['preampDb'];
      final gains = json['gains'];
      if (preamp is! num ||
          !preamp.isFinite ||
          gains is! List ||
          gains.length != frequenciesHz.length ||
          gains.any((gain) => gain is! num || !gain.isFinite)) {
        return EqualizerSettings();
      }
      return EqualizerSettings(
        enabled: json['enabled'] as bool,
        preampDb: preamp.toDouble(),
        gains: gains.map((gain) => (gain as num).toDouble()).toList(),
      );
    } on FormatException {
      return EqualizerSettings();
    }
  }

  static double _bounded(double value, double min, double max) =>
      value.isFinite ? value.clamp(min, max) : 0;

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! EqualizerSettings ||
        enabled != other.enabled ||
        preampDb != other.preampDb) {
      return false;
    }
    for (var i = 0; i < gains.length; i++) {
      if (gains[i] != other.gains[i]) return false;
    }
    return true;
  }

  @override
  int get hashCode => Object.hash(enabled, preampDb, Object.hashAll(gains));
}

enum EqualizerPreset {
  flat('flat', '平直', [0, 0, 0, 0, 0, 0, 0, 0, 0, 0]),
  bassBoost('bassBoost', '低音增强', [4, 4, 3, 1, 0, 0, 0, 0, 0, 0]),
  vocal('vocal', '人声', [-2, -1, 0, 1, 2, 3, 2, 1, 0, -1]),
  rock('rock', '摇滚', [3, 2, 1, -1, -2, -1, 1, 2, 3, 2]),
  classical('classical', '古典', [2, 1, 0, 0, 0, 0, 0, 1, 2, 2]);

  const EqualizerPreset(this.id, this.label, this.gains);

  final String id;
  final String label;
  final List<double> gains;
}

abstract interface class AudioEqualizerBackend {
  Future<void> apply(EqualizerSettings settings);
}

/// A failed mutation could not be rolled back to a verified native state.
final class EqualizerStateUnknownException implements Exception {
  const EqualizerStateUnknownException();
}

/// Optional native health events, including filter failures after media opens.
abstract interface class AudioEqualizerHealth {
  Stream<void> get failures;
}
