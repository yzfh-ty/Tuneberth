import 'dart:async';

import 'package:flutter/foundation.dart';

import '../domain/equalizer_settings.dart';

/// Serializes native mutations and persistence so late operations cannot
/// overwrite a newer curve. Only successfully applied settings are published.
final class EqualizerController extends ChangeNotifier {
  EqualizerController({
    this.backend,
    EqualizerSettings? initialSettings,
    this.saveSettings,
  }) : _initialSettings = initialSettings ?? EqualizerSettings(),
       _settings = (initialSettings ?? EqualizerSettings()).copyWith(
         enabled: false,
       ),
       _requested = initialSettings ?? EqualizerSettings() {
    final source = backend;
    if (source is AudioEqualizerHealth) {
      _healthSubscription = (source as AudioEqualizerHealth).failures.listen(
        (_) => _healthFailed(),
        onError: (Object _, StackTrace _) => _healthFailed(),
      );
    }
  }

  final AudioEqualizerBackend? backend;
  final EqualizerSettings _initialSettings;
  final Future<void> Function(EqualizerSettings)? saveSettings;
  EqualizerSettings _settings;
  EqualizerSettings _requested;
  Future<void> _tail = Future<void>.value();
  Future<void>? _initialization;
  Future<void>? _closing;
  StreamSubscription<void>? _healthSubscription;
  Future<void>? _healthCancellation;
  int _generation = 0;
  int _healthEpoch = 0;
  int _pending = 0;
  bool _started = false;
  bool _accepting = true;
  bool _disposed = false;
  bool _stateUnknown = false;
  String? _errorMessage;

  static const _unknownMessage = '音效状态未确认，请关闭音效或重试';

  EqualizerSettings get settings => _settings;
  bool get supported => backend != null;
  bool get busy => _pending > 0;
  String? get errorMessage => _errorMessage;

  Future<void> initialize() {
    if (!_accepting) return Future<void>.value();
    if (_started) return _initialization ?? _tail;
    _started = true;
    return _initialization = _submit(_initialSettings, persist: false);
  }

  Future<void> update(EqualizerSettings settings) {
    if (!_accepting) return Future<void>.value();
    _started = true;
    return _submit(settings, persist: true);
  }

  Future<void> retry() {
    if (!_accepting) return Future<void>.value();
    _started = true;
    return _submit(_requested, persist: true);
  }

  Future<void> _submit(EqualizerSettings target, {required bool persist}) {
    _requested = target;
    final targetBackend = backend;
    if (targetBackend == null) {
      _errorMessage = '当前播放引擎不支持均衡器';
      _notify();
      return Future<void>.value();
    }
    final generation = ++_generation;
    _pending++;
    final operation = _tail.then((_) async {
      // Intermediate slider values waiting behind a native call have never
      // become audible. Skip them and apply the newest requested curve.
      if (generation != _generation) return;
      final healthEpoch = _healthEpoch;
      try {
        await targetBackend.apply(target);
      } on EqualizerStateUnknownException {
        _healthFailed();
        return;
      } catch (_) {
        if (generation == _generation && !_stateUnknown) {
          _errorMessage = '均衡器未能生效，请重试或关闭';
        }
        return;
      }
      _settings = target;
      if (generation == _generation && healthEpoch == _healthEpoch) {
        _stateUnknown = false;
        _errorMessage = null;
      }
      if (persist) {
        try {
          await saveSettings?.call(target);
        } catch (_) {
          if (generation == _generation && !_stateUnknown) {
            _errorMessage = '音效已生效，但未能保存设置，请重试';
          }
        }
      }
    });
    final accepted = operation.whenComplete(() {
      _pending--;
      _notify();
    });
    // Publish busy only after installing the actual drain. A listener may
    // synchronously retire the graph or enqueue another setting here.
    _tail = accepted;
    _notify();
    return accepted;
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  void _healthFailed() {
    if (_disposed) return;
    _healthEpoch++;
    _stateUnknown = true;
    _errorMessage = _unknownMessage;
    _notify();
  }

  Future<void> _stopHealthListening() =>
      _healthCancellation ??= _cancelHealthSubscription();

  Future<void> _cancelHealthSubscription() async {
    final subscription = _healthSubscription;
    _healthSubscription = null;
    try {
      await subscription?.cancel();
    } catch (_) {
      // A faulty health adapter must not prevent the player owner cleaning up.
    }
  }

  /// Finish the last user request before its player and preferences are closed.
  void beginRetirement() {
    _accepting = false;
  }

  Future<void> drainForRetirement() {
    beginRetirement();
    return _tail;
  }

  Future<void> close() => _closing ??= _close();

  Future<void> _close() async {
    await drainForRetirement();
    await _stopHealthListening();
    dispose();
  }

  @override
  void dispose() {
    if (_disposed) return;
    _accepting = false;
    _disposed = true;
    unawaited(_stopHealthListening());
    super.dispose();
  }
}
