import 'dart:async';

import 'owner_rpc.dart';

/// Confirms the native execution reference before work can outlive a UI
/// exchange. Every transition is acknowledged in order, including a short job
/// which finishes before its first native acknowledgement arrives.
final class OwnerRuntimeActivity {
  OwnerRuntimeActivity({required this._report, required this._onFailure});

  final Future<void> Function(bool active) _report;
  final void Function() _onFailure;
  Future<void> _tail = Future.value();
  int _holds = 0;
  bool _downloadsActive = false;
  bool? _requested;
  bool? _confirmed;
  bool _failed = false;

  void setDownloadsActive(bool active) {
    _downloadsActive = active;
    _schedule();
  }

  void _schedule() {
    final active = _holds > 0 || _downloadsActive;
    if (_requested == active) return;
    _requested = active;
    _tail = _tail.then((_) async {
      try {
        await _report(active);
        _confirmed = active;
      } catch (_) {
        if (!_failed) {
          _failed = true;
          _onFailure();
        }
      }
    });
  }

  Future<void> flush() async {
    // A listener may append another report while the preceding ACK is being
    // delivered. Do not certify an older tail as the current native state.
    while (true) {
      final pending = _tail;
      await pending;
      if (identical(pending, _tail)) break;
    }
    if (_failed || _confirmed != _requested) {
      throw const OwnerUnavailableException();
    }
  }

  Future<T> run<T>(Future<T> Function() action) async {
    _holds++;
    _schedule();
    try {
      await flush();
      return await action();
    } finally {
      _holds--;
      _schedule();
      await flush();
    }
  }
}
