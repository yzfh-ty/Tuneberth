import 'dart:async';

import 'package:flutter/foundation.dart';

import '../domain/replay_gain_settings.dart';

/// Publishes only verified native settings and serializes persistence with DSP.
final class ReplayGainController extends ChangeNotifier {
  ReplayGainController({
    this.backend,
    ReplayGainSettings? initialSettings,
    this.saveSettings,
  }) : _initialSettings = initialSettings ?? ReplayGainSettings(),
       _settings = (initialSettings ?? ReplayGainSettings()).copyWith(
         mode: ReplayGainMode.off,
       ),
       _requested = initialSettings ?? ReplayGainSettings();

  final AudioReplayGainBackend? backend;
  final Future<void> Function(ReplayGainSettings)? saveSettings;
  final ReplayGainSettings _initialSettings;
  ReplayGainSettings _settings;
  ReplayGainSettings _requested;
  Future<void> _tail = Future.value();
  Future<void>? _initialization;
  Future<void>? _closing;
  int _generation = 0;
  int _pending = 0;
  bool _started = false;
  bool _accepting = true;
  bool _disposed = false;
  bool _stateUnknown = false;
  String? _errorMessage;

  ReplayGainSettings get settings => _settings;
  bool get supported => backend != null;
  bool get busy => _pending > 0;
  String? get errorMessage => _errorMessage;

  Future<void> initialize() {
    if (!_accepting) return Future.value();
    if (_started) return _initialization ?? _tail;
    _started = true;
    return _initialization = _submit(_initialSettings, persist: false);
  }

  Future<void> update(ReplayGainSettings settings) {
    if (!_accepting) return Future.value();
    _started = true;
    return _submit(settings, persist: true);
  }

  Future<void> retry() {
    if (!_accepting) return Future.value();
    _started = true;
    return _submit(_requested, persist: true);
  }

  Future<void> _submit(ReplayGainSettings target, {required bool persist}) {
    _requested = target;
    final targetBackend = backend;
    if (targetBackend == null) {
      _errorMessage = '当前播放引擎不支持响度补偿';
      _notify();
      return Future.value();
    }
    final generation = ++_generation;
    _pending++;
    final operation = _tail.then((_) async {
      if (generation != _generation) return;
      try {
        await targetBackend.apply(target);
      } on ReplayGainStateUnknownException {
        _stateUnknown = true;
        _errorMessage = '响度状态未确认，请关闭响度补偿或重试';
        return;
      } catch (_) {
        if (generation == _generation && !_stateUnknown) {
          _errorMessage = '响度补偿未能生效，请重试或关闭';
        }
        return;
      }
      _settings = target;
      _stateUnknown = false;
      if (generation == _generation) _errorMessage = null;
      if (persist) {
        try {
          await saveSettings?.call(target);
        } catch (_) {
          if (generation == _generation) {
            _errorMessage = '响度补偿已生效，但未能保存设置，请重试';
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
    dispose();
  }

  @override
  void dispose() {
    if (_disposed) return;
    _accepting = false;
    _disposed = true;
    super.dispose();
  }
}
