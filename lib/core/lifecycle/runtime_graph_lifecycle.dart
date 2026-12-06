/// Permissions for a graph that is built before ordinary writers may run.
/// Accepted work from an active graph may still persist while it retires.
enum RuntimeGraphPhase {
  preparing,
  prepared,
  activating,
  active,
  retiring,
  retired,
}

final class RuntimeGraphLifecycle {
  RuntimeGraphLifecycle.active()
    : _phase = RuntimeGraphPhase.active,
      _wasActivated = true;

  RuntimeGraphLifecycle.preparing() : _phase = RuntimeGraphPhase.preparing;

  RuntimeGraphPhase _phase;
  bool _wasActivated = false;

  RuntimeGraphPhase get phase => _phase;
  bool get isActive => _phase == RuntimeGraphPhase.active;
  bool get isPrepared =>
      _phase == RuntimeGraphPhase.preparing ||
      _phase == RuntimeGraphPhase.prepared;
  bool get canPersist => _wasActivated && _phase != RuntimeGraphPhase.retired;

  void requireActive() {
    if (!isActive) throw StateError('播放器运行图尚未激活或正在关闭');
  }

  void markPrepared() =>
      _move(RuntimeGraphPhase.preparing, RuntimeGraphPhase.prepared);

  void beginActivation() =>
      _move(RuntimeGraphPhase.prepared, RuntimeGraphPhase.activating);

  void activate() {
    _move(RuntimeGraphPhase.activating, RuntimeGraphPhase.active);
    _wasActivated = true;
  }

  void retire() {
    if (_phase == RuntimeGraphPhase.retiring ||
        _phase == RuntimeGraphPhase.retired) {
      return;
    }
    _phase = RuntimeGraphPhase.retiring;
  }

  void finishRetirement() =>
      _move(RuntimeGraphPhase.retiring, RuntimeGraphPhase.retired);

  void _move(RuntimeGraphPhase from, RuntimeGraphPhase to) {
    if (_phase != from) throw StateError('播放器运行图生命周期顺序无效');
    _phase = to;
  }
}
