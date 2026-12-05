import 'dart:convert';

enum ReplayGainMode { off, track, album }

/// Uses embedded ReplayGain tags; it never scans or rewrites audio files.
final class ReplayGainSettings {
  factory ReplayGainSettings({
    ReplayGainMode mode = ReplayGainMode.off,
    double preampDb = 0,
    double fallbackDb = 0,
    bool preventClipping = true,
  }) => ReplayGainSettings._(
    mode: mode,
    preampDb: _bounded(preampDb, -12, 12),
    fallbackDb: _bounded(fallbackDb, -12, 0),
    preventClipping: preventClipping,
  );

  const ReplayGainSettings._({
    required this.mode,
    required this.preampDb,
    required this.fallbackDb,
    required this.preventClipping,
  });

  final ReplayGainMode mode;
  final double preampDb;
  final double fallbackDb;
  final bool preventClipping;

  ReplayGainSettings copyWith({
    ReplayGainMode? mode,
    double? preampDb,
    double? fallbackDb,
    bool? preventClipping,
  }) => ReplayGainSettings(
    mode: mode ?? this.mode,
    preampDb: preampDb ?? this.preampDb,
    fallbackDb: fallbackDb ?? this.fallbackDb,
    preventClipping: preventClipping ?? this.preventClipping,
  );

  String encode() => jsonEncode({
    'version': 1,
    'mode': mode.name,
    'preampDb': preampDb,
    'fallbackDb': fallbackDb,
    'preventClipping': preventClipping,
  });

  /// Unknown, mistyped, non-finite or incomplete records fail closed.
  static ReplayGainSettings tryDecode(String? value) {
    if (value == null || value.isEmpty || value.length > 4096) {
      return ReplayGainSettings();
    }
    try {
      final json = jsonDecode(value);
      if (json is! Map || json['version'] is! int || json['version'] != 1) {
        return ReplayGainSettings();
      }
      final mode = json['mode'];
      final preamp = json['preampDb'];
      final fallback = json['fallbackDb'];
      final clipping = json['preventClipping'];
      if (mode is! String ||
          !ReplayGainMode.values.any((item) => item.name == mode) ||
          preamp is! num ||
          !preamp.isFinite ||
          fallback is! num ||
          !fallback.isFinite ||
          clipping is! bool) {
        return ReplayGainSettings();
      }
      return ReplayGainSettings(
        mode: ReplayGainMode.values.byName(mode),
        preampDb: preamp.toDouble(),
        fallbackDb: fallback.toDouble(),
        preventClipping: clipping,
      );
    } on FormatException {
      return ReplayGainSettings();
    }
  }

  static double _bounded(double value, double minimum, double maximum) =>
      value.isFinite ? value.clamp(minimum, maximum) : 0;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ReplayGainSettings &&
          mode == other.mode &&
          preampDb == other.preampDb &&
          fallbackDb == other.fallbackDb &&
          preventClipping == other.preventClipping;

  @override
  int get hashCode => Object.hash(mode, preampDb, fallbackDb, preventClipping);
}

abstract interface class AudioReplayGainBackend {
  Future<void> apply(ReplayGainSettings settings);
}

/// A native mutation and its rollback could not both be verified.
final class ReplayGainStateUnknownException implements Exception {
  const ReplayGainStateUnknownException();
}
