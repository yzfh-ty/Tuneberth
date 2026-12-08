import 'dart:async';

import 'package:flutter/foundation.dart';

import '../core/platform/desktop_tray.dart';
import '../core/platform/desktop_window.dart';
import '../core/storage/app_preferences.dart';
import '../features/playback/presentation/playback_coordinator.dart';
import 'app_runtime_host.dart';

final class DesktopShellNotice {
  const DesktopShellNotice(this.sequence, this.message);
  final int sequence;
  final String message;
}

/// One process owner for the tray and window policy. It observes the current
/// runtime graph rather than retaining controllers belonging to a retired UI.
class DesktopShellController extends ChangeNotifier {
  DesktopShellController({
    required this.runtime,
    required this.window,
    required this.tray,
    required this.preferences,
  }) : _closeToTray = preferences.closeToTray {
    runtime.addListener(_runtimeChanged);
    _trayActions = tray.actions.listen(_onTrayAction);
    _trayAvailability = tray.availability.listen(_availabilityChanged);
    _runtimeChanged();
  }

  final AppRuntimeHost runtime;
  final DesktopWindow window;
  final DesktopTray tray;
  final AppPreferences preferences;
  late final StreamSubscription<DesktopTrayAction> _trayActions;
  late final StreamSubscription<bool> _trayAvailability;
  PlaybackCoordinator? _playback;
  Future<void>? _initialization;
  Future<void>? _menuOperation;
  Future<void>? _settingOperation;
  bool? _settingTarget;
  Future<void>? _hideOperation;
  Future<void>? _showOperation;
  Future<void>? _exitOperation;
  Future<void>? _requestingExit;
  DesktopTrayMenu? _desiredMenu;
  Object? _lastMenuAttempt;
  bool _initialized = false;
  bool _closeToTray;
  bool _initializing = false;
  bool _menuHealthy = false;
  bool _hidden = false;
  bool _exiting = false;
  bool _forceExit = false;
  bool _closed = false;
  bool _disposed = false;
  int _noticeSequence = 0;
  DesktopShellNotice? _notice;

  bool get available =>
      _initialized && _menuHealthy && tray.available && !_closed;
  bool get _terminalRuntime =>
      runtime.phase == AppRuntimePhase.closing ||
      runtime.phase == AppRuntimePhase.closed;
  bool get canHideToTray => available && !_exiting && !_terminalRuntime;
  bool get closeToTray => _closeToTray;
  bool get hidden => _hidden;
  bool get exiting => _exiting;
  bool get initializing => _initializing;
  bool get saving => _settingOperation != null;
  DesktopShellNotice? get notice => _notice;

  void _changed() {
    if (!_disposed) notifyListeners();
  }

  void _report(String message) {
    _notice = DesktopShellNotice(++_noticeSequence, message);
    _changed();
  }

  Future<void> initialize() {
    if (_exiting || _closed || _terminalRuntime) {
      return Future.error(StateError('播放器正在退出'));
    }
    final existing = _initialization;
    if (existing != null) return existing;
    final completion = Completer<void>();
    _initialization = completion.future;
    _initializing = true;
    unawaited(() async {
      try {
        await tray.initialize();
        _initialized = true;
        if (!_exiting) {
          _queueMenu();
          await _menuOperation;
        }
      } catch (_) {
        _initialized = false;
        if (identical(_initialization, completion.future)) {
          _initialization = null;
        }
        if (!_exiting) _report('系统托盘暂不可用，关闭窗口将退出；可以重试。');
      } finally {
        _initializing = false;
        completion.complete();
        _changed();
      }
    }());
    _changed();
    return completion.future;
  }

  Future<void> retryTray() async {
    if (_exiting || _closed || _terminalRuntime) throw StateError('播放器正在退出');
    _lastMenuAttempt = null;
    await initialize();
    _queueMenu();
    await _menuOperation;
  }

  void _runtimeChanged() {
    final next = runtime.isReady ? runtime.current.playbackCoordinator : null;
    if (!identical(_playback, next)) {
      _playback?.removeListener(_queueMenu);
      _playback = next;
      _playback?.addListener(_queueMenu);
    }
    _queueMenu();
  }

  Object _menuKey(DesktopTrayMenu menu) => (
    menu.title,
    menu.isPlaying,
    menu.canTogglePlayback,
    menu.canGoPrevious,
    menu.canGoNext,
    menu.exiting,
  );

  void _queueMenu() {
    if (_closed || _disposed) return;
    final playback = runtime.isReady
        ? runtime.current.playbackCoordinator
        : null;
    final title = playback?.currentTrack?.displayTitle ?? '听泊 · Tuneberth';
    final singleLine = title.replaceAll(RegExp(r'[\r\n\t]'), ' ');
    final shortTitle = String.fromCharCodes(singleLine.runes.take(120));
    _desiredMenu = DesktopTrayMenu(
      title: shortTitle.length < singleLine.length
          ? '$shortTitle…'
          : singleLine,
      isPlaying: playback?.isPlaying ?? false,
      canTogglePlayback: !_exiting && playback?.currentTrack != null,
      canGoPrevious: !_exiting && (playback?.canGoPrevious ?? false),
      canGoNext: !_exiting && (playback?.canGoNext ?? false),
      exiting: _exiting,
    );
    if (!_initialized ||
        !tray.available ||
        _menuOperation != null ||
        _menuKey(_desiredMenu!) == _lastMenuAttempt) {
      return;
    }
    final completion = Completer<void>();
    _menuOperation = completion.future;
    unawaited(() async {
      try {
        while (!_closed && tray.available) {
          final menu = _desiredMenu!;
          final key = _menuKey(menu);
          if (key == _lastMenuAttempt) break;
          _lastMenuAttempt = key;
          try {
            await tray.update(menu);
            _menuHealthy = true;
          } catch (_) {
            _menuHealthy = false;
            if (!_exiting) {
              _report('托盘菜单暂不可用，关闭窗口将退出；可以重试。');
              unawaited(_restoreHiddenWindow());
            }
            break;
          }
          _changed();
        }
      } finally {
        _menuOperation = null;
        completion.complete();
      }
    }());
  }

  void _availabilityChanged(bool value) {
    _menuHealthy = false;
    _lastMenuAttempt = null;
    if (value) {
      _queueMenu();
    } else if (!_exiting) {
      unawaited(_restoreHiddenWindow());
    }
    _changed();
  }

  Future<void> _restoreHiddenWindow() async {
    await _hideOperation?.catchError((Object _) {});
    if (!_hidden || _exiting || _closed) return;
    try {
      await showWindow();
      _report('系统托盘已不可用，窗口已恢复；关闭窗口将退出。');
    } catch (_) {
      _report('系统托盘已不可用，暂时无法恢复窗口，请重新打开听泊。');
    }
  }

  Future<void> setCloseToTray(bool value) {
    if (_exiting || _closed || _terminalRuntime) {
      return Future.error(StateError('播放器正在退出'));
    }
    if (value && !available) return Future.error(StateError('系统托盘暂不可用'));
    final existing = _settingOperation;
    if (existing != null) {
      return value == _settingTarget
          ? existing
          : Future.error(StateError('设置正在保存，请稍候'));
    }
    final completion = Completer<void>();
    _settingOperation = completion.future;
    _settingTarget = value;
    unawaited(() async {
      try {
        await preferences.setCloseToTray(value);
        _closeToTray = value;
        completion.complete();
      } catch (error, stack) {
        _report('桌面后台播放设置未能保存，请重试。');
        completion.completeError(error, stack);
      } finally {
        _settingOperation = null;
        _settingTarget = null;
        _changed();
      }
    }());
    _changed();
    return completion.future;
  }

  Future<void> hideToTray() {
    if (!canHideToTray) {
      return Future.error(StateError('系统托盘暂不可用，无法隐藏窗口'));
    }
    final existing = _hideOperation;
    if (existing != null) return existing;
    final completion = Completer<void>();
    _hideOperation = completion.future;
    unawaited(() async {
      try {
        await _showOperation;
        if (!available || _exiting) throw StateError('系统托盘暂不可用');
        await window.hide();
        _hidden = true;
        if (!available && !_exiting) {
          // Do not wait on showWindow here: it itself waits for this exact
          // accepted hide. Confirm visibility before completing that hide.
          await window.activate();
          _hidden = false;
        }
        completion.complete();
      } catch (error, stack) {
        completion.completeError(error, stack);
      } finally {
        _hideOperation = null;
        _changed();
      }
    }());
    return completion.future;
  }

  Future<void> showWindow() {
    final existing = _showOperation;
    if (existing != null) return existing;
    final completion = Completer<void>();
    _showOperation = completion.future;
    unawaited(() async {
      try {
        await _hideOperation?.catchError((Object _) {});
        await window.activate();
        _hidden = false;
        completion.complete();
      } catch (error, stack) {
        completion.completeError(error, stack);
      } finally {
        _showOperation = null;
        _changed();
      }
    }());
    return completion.future;
  }

  Future<DesktopCloseAction> handleWindowClose() async {
    // A close during a preference write uses only its durable acknowledgement,
    // never SharedPreferences' optimistic in-memory value.
    await _settingOperation;
    if (!_forceExit && !_exiting && closeToTray && _initializing) {
      await _initialization;
    }
    if (!_forceExit &&
        !_exiting &&
        closeToTray &&
        tray.available &&
        !_menuHealthy) {
      await _menuOperation;
    }
    if (!_forceExit && closeToTray && canHideToTray) {
      await hideToTray();
      return DesktopCloseAction.hide;
    }
    await _finishExit();
    return DesktopCloseAction.exit;
  }

  Future<void> requestExit() {
    final existing = _requestingExit;
    if (existing != null) return existing;
    final completion = Completer<void>();
    _requestingExit = completion.future;
    _forceExit = true;
    unawaited(() async {
      try {
        await _finishExit();
        await window.requestClose();
        completion.complete();
      } catch (error, stack) {
        if (!_closed) _forceExit = false;
        _report('退出尚未完成，窗口已保留；请再次关闭窗口重试。');
        try {
          await showWindow();
        } catch (_) {}
        completion.completeError(error, stack);
      } finally {
        _requestingExit = null;
      }
    }());
    return completion.future;
  }

  Future<void> close() => _finishExit();

  Future<void> _finishExit() {
    final existing = _exitOperation;
    if (existing != null) return existing;
    final completion = Completer<void>();
    _exitOperation = completion.future;
    _exiting = true;
    // Revoke process/graph admission before any tray or preference wait. New
    // external opens cannot enter while native tray cleanup is still pending.
    final runtimeClosing = runtime.close();
    runtimeClosing.ignore();
    unawaited(() async {
      try {
        await _initialization;
        await _settingOperation?.catchError((Object _) {});
        await _hideOperation?.catchError((Object _) {});
        await _showOperation?.catchError((Object _) {});
        await _menuOperation;
        await preferences.drainAcceptedWrites();
        await runtimeClosing;
        await tray.close();
        runtime.removeListener(_runtimeChanged);
        _playback?.removeListener(_queueMenu);
        _playback = null;
        await _trayActions.cancel();
        await _trayAvailability.cancel();
        _closed = true;
        completion.complete();
      } catch (error, stack) {
        _exitOperation = null;
        _exiting = false;
        _queueMenu();
        try {
          await showWindow();
        } catch (_) {}
        _report('退出尚未完成，窗口已保留；请再次关闭窗口重试。');
        completion.completeError(error, stack);
      } finally {
        _changed();
      }
    }());
    _queueMenu();
    _changed();
    return completion.future;
  }

  void _onTrayAction(DesktopTrayAction action) {
    unawaited(() async {
      try {
        if (action == DesktopTrayAction.show) {
          await showWindow();
        } else if (action == DesktopTrayAction.exit) {
          await requestExit();
        } else if (!_exiting && runtime.isReady) {
          final playback = runtime.current.playbackCoordinator;
          switch (action) {
            case DesktopTrayAction.togglePlayback:
              await playback.togglePlayPause();
            case DesktopTrayAction.previous:
              await playback.previous();
            case DesktopTrayAction.next:
              await playback.next();
            case DesktopTrayAction.show || DesktopTrayAction.exit:
              break;
          }
        }
      } catch (_) {
        if (!_closed) _report('托盘操作未完成，请在窗口中重试。');
      }
    }());
  }

  @override
  void dispose() {
    if (!_closed) throw StateError('请先等待桌面进程资源关闭');
    _disposed = true;
    super.dispose();
  }
}
