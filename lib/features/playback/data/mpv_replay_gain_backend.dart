import 'package:media_kit/media_kit.dart';

import '../domain/replay_gain_settings.dart';

/// Controls only mpv's native ReplayGain options, never `af` or user `volume`.
///
/// Native property setters can fail silently in media_kit. Every transaction
/// reads all four properties back; rejected transactions restore and verify the
/// exact previous native values rather than guessing from application state.
final class MpvReplayGainBackend implements AudioReplayGainBackend {
  MpvReplayGainBackend({
    required this.writeProperty,
    required this.readProperty,
    this.pause,
  });

  factory MpvReplayGainBackend.fromPlayer(Player player) {
    final native = player.platform;
    if (native is! NativePlayer) {
      throw UnsupportedError('ReplayGain requires a native audio player');
    }
    return MpvReplayGainBackend(
      writeProperty: (name, value) =>
          native.setProperty('options/$name', value),
      readProperty: (name) => native.getProperty('options/$name'),
      pause: player.pause,
    );
  }

  final Future<void> Function(String name, String value) writeProperty;
  final Future<String> Function(String name) readProperty;
  final Future<void> Function()? pause;
  Future<void> _tail = Future.value();
  bool _accepting = true;
  Future<void>? _closing;
  bool _stateUnknown = false;

  /// The owning engine must reject play until an apply/recovery verifies state.
  bool get stateUnknown => _stateUnknown;

  @override
  Future<void> apply(ReplayGainSettings settings) =>
      _enqueue(() => _apply(settings));

  /// Serializes the whole resume operation with native gain transactions.
  /// The action must not re-enter apply/gate; native pause stays outside it.
  Future<void> runWhenConfirmed(Future<void> Function() action) =>
      _enqueue(() async {
        if (_stateUnknown) throw const ReplayGainStateUnknownException();
        await action();
      });

  Future<void> _enqueue(Future<void> Function() action) {
    if (!_accepting) {
      return Future.error(StateError('ReplayGain backend is closed'));
    }
    final operation = _tail.then((_) => action());
    _tail = operation.catchError((Object _) {});
    return operation;
  }

  Future<void> _apply(ReplayGainSettings settings) async {
    MpvReplayGainSnapshot? previous;
    try {
      previous = await _read();
    } catch (_) {
      // Explicit off is also the recovery operation for an unknown state.
      // Other changes cannot begin without a trustworthy rollback snapshot.
      if (settings.mode != ReplayGainMode.off) {
        await _markUnknown();
        throw const ReplayGainStateUnknownException();
      }
    }
    final target = MpvReplayGainSnapshot._fromSettings(settings);
    try {
      await _write(target);
      await _verify(target);
      _stateUnknown = false;
    } catch (error, stack) {
      var rollbackVerified = false;
      if (previous != null) {
        try {
          await _write(previous);
          await _verify(previous);
          rollbackVerified = true;
        } catch (_) {}
      }
      if (rollbackVerified) {
        _stateUnknown = false;
        Error.throwWithStackTrace(error, stack);
      }
      await _markUnknown();
      throw const ReplayGainStateUnknownException();
    }
  }

  Future<void> _markUnknown() async {
    _stateUnknown = true;
    try {
      await pause?.call();
    } catch (_) {}
  }

  /// Captures all four native options inside the backend's mutation queue.
  Future<MpvReplayGainSnapshot> captureNativeState() {
    if (!_accepting) {
      return Future.error(StateError('ReplayGain backend is closed'));
    }
    final operation = _tail.then((_) => _read());
    _tail = operation.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return operation;
  }

  /// Restores the exact native options captured before a composite mutation.
  Future<void> restoreNativeState(MpvReplayGainSnapshot snapshot) =>
      _enqueue(() async {
        try {
          await _write(snapshot);
          await _verify(snapshot);
          _stateUnknown = false;
        } catch (_) {
          await _markUnknown();
          throw const ReplayGainStateUnknownException();
        }
      });

  Future<MpvReplayGainSnapshot> _read() async {
    final mode = (await readProperty('replaygain')).trim();
    final preamp = double.tryParse(await readProperty('replaygain-preamp'));
    final fallback = double.tryParse(await readProperty('replaygain-fallback'));
    final clipping = (await readProperty('replaygain-clip')).trim();
    if (!const ['no', 'track', 'album'].contains(mode) ||
        preamp == null ||
        !preamp.isFinite ||
        fallback == null ||
        !fallback.isFinite ||
        !const ['yes', 'no'].contains(clipping)) {
      throw StateError('Native ReplayGain state could not be read');
    }
    return MpvReplayGainSnapshot._(mode, preamp, fallback, clipping == 'yes');
  }

  Future<void> _write(MpvReplayGainSnapshot state) async {
    // While changing controls, inactive replaygain must not expose a previous
    // positive fallback. Configure preamp/peak policy before enabling tags.
    await writeProperty('replaygain-fallback', '0');
    await writeProperty('replaygain', 'no');
    await writeProperty('replaygain-clip', 'no');
    await writeProperty('replaygain-preamp', state.preampDb.toString());
    await writeProperty('replaygain-clip', state.allowClipping ? 'yes' : 'no');
    await writeProperty('replaygain-fallback', state.fallbackDb.toString());
    await writeProperty('replaygain', state.mode);
  }

  Future<void> _verify(MpvReplayGainSnapshot expected) async {
    final actual = await _read();
    if (actual.mode != expected.mode ||
        actual.allowClipping != expected.allowClipping ||
        (actual.preampDb - expected.preampDb).abs() > 0.0001 ||
        (actual.fallbackDb - expected.fallbackDb).abs() > 0.0001) {
      throw StateError('ReplayGain options were not confirmed');
    }
  }

  /// Drain accepted mutations before the owning player is destroyed.
  Future<void> close() => _closing ??= _close();
  Future<void> _close() async {
    _accepting = false;
    await _tail;
  }
}

final class MpvReplayGainSnapshot {
  const MpvReplayGainSnapshot._(
    this.mode,
    this.preampDb,
    this.fallbackDb,
    this.allowClipping,
  );

  factory MpvReplayGainSnapshot._fromSettings(ReplayGainSettings settings) {
    if (settings.mode == ReplayGainMode.off) {
      // mpv applies fallback even with replaygain=no. Off must reset it to 0.
      return const MpvReplayGainSnapshot._('no', 0, 0, false);
    }
    return MpvReplayGainSnapshot._(
      settings.mode.name,
      settings.preampDb,
      settings.fallbackDb,
      !settings.preventClipping, // mpv replaygain-clip=yes ALLOWS clipping.
    );
  }
  final String mode;
  final double preampDb;
  final double fallbackDb;
  final bool allowClipping;
}
