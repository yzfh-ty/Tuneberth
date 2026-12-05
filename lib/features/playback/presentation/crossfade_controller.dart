import 'package:flutter/foundation.dart';

import '../domain/crossfade_control.dart';

/// Serializes settings changes and persistence without claiming an unconfirmed
/// change has taken effect. Capability describes the current source/output;
/// [supported] describes whether this host can configure the feature at all.
final class CrossfadeController extends ChangeNotifier {
  CrossfadeController({
    this.backend,
    CrossfadeSettings? initialSettings,
    this.saveSettings,
    this.applySettings,
  }) : _initialSettings = _validated(initialSettings),
       _settings = _validated(initialSettings).copyWith(enabled: false),
       _requested = _validated(initialSettings);

  final CrossfadeControl? backend;
  final Future<void> Function(CrossfadeSettings)? saveSettings;

  /// Allows the coordinator to invalidate and rebuild its successor plan in
  /// the same operation. The backend still confirms the resulting settings.
  final Future<void> Function(CrossfadeSettings)? applySettings;
  final CrossfadeSettings _initialSettings;
  CrossfadeSettings _settings;
  CrossfadeSettings _requested;
  Future<void> _tail = Future.value();
  Future<void>? _initialization;
  Future<void>? _closing;
  int _generation = 0;
  int _pending = 0;
  bool _started = false;
  bool _accepting = true;
  bool _disposed = false;
  String? _errorMessage;

  CrossfadeSettings get settings => _settings;
  bool get supported => backend != null;
  CrossfadeCapability get capability =>
      backend?.crossfadeCapability ??
      const CrossfadeCapability(
        available: false,
        unavailableReason: '当前平台尚未开放交叉淡化',
      );
  bool get busy => _pending > 0;
  String? get errorMessage => _errorMessage;

  static CrossfadeSettings _validated(CrossfadeSettings? value) {
    final settings = value ?? const CrossfadeSettings();
    settings.validate();
    return settings;
  }

  Future<void> initialize() {
    if (!_accepting) return Future.value();
    if (_started) return _initialization ?? _tail;
    _started = true;
    return _initialization = _submit(_initialSettings, persist: false);
  }

  Future<void> update(CrossfadeSettings settings) {
    if (!_accepting) return Future.value();
    settings.validate();
    _started = true;
    return _submit(settings, persist: true);
  }

  Future<void> retry() {
    if (!_accepting) return Future.value();
    _started = true;
    return _submit(_requested, persist: true);
  }

  Future<void> _submit(CrossfadeSettings target, {required bool persist}) {
    _requested = target;
    final targetBackend = backend;
    if (targetBackend == null) {
      _errorMessage = capability.unavailableReason;
      _notify();
      return Future.value();
    }
    final generation = ++_generation;
    _pending++;
    _notify();
    final operation = _tail.then((_) async {
      if (generation != _generation) return;
      try {
        await (applySettings ?? targetBackend.setCrossfadeSettings)(target);
        if (targetBackend.crossfadeSettings != target) {
          throw StateError('Crossfade settings were not confirmed');
        }
      } catch (_) {
        if (generation == _generation) {
          _errorMessage = '交叉淡化设置未能确认，请重试或关闭';
        }
        return;
      }
      _settings = target;
      if (generation == _generation) _errorMessage = null;
      if (persist) {
        try {
          await saveSettings?.call(target);
        } catch (_) {
          if (generation == _generation) {
            _errorMessage = '交叉淡化已生效，但未能保存设置，请重试';
          }
        }
      }
    });
    _tail = operation.whenComplete(() {
      _pending--;
      _notify();
    });
    return _tail;
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  Future<void> close() => _closing ??= _close();

  Future<void> _close() async {
    _accepting = false;
    await _tail;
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
