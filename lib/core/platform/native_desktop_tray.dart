import 'dart:async';
import 'dart:io';

import 'package:tray_manager/tray_manager.dart' as native;

import 'desktop_tray.dart';
import 'linux_tray_host.dart';

/// Narrow ownership seam for tests; a returned handle owns every native
/// allocation made by its subsequent updates, even when an update fails.
abstract interface class DesktopTrayNativeProvider {
  bool get supported;
  Future<DesktopTrayNativeHandle> create(
    void Function(DesktopTrayAction) onAction,
  );
}

abstract interface class DesktopTrayNativeHandle {
  String? get linuxIdentifier;
  Future<void> update(DesktopTrayMenu menu);
  Future<void> close();
}

/// A single process tray, with independent panel health and native ownership.
/// Failed cleanup retains its exact handle and blocks replacement until retry.
final class NativeDesktopTray implements DesktopTray {
  NativeDesktopTray({
    DesktopTrayNativeProvider? provider,
    LinuxTrayHostMonitor? linuxHost,
    bool? linux,
    this.registrationTimeout = const Duration(seconds: 3),
    this.retryDelay = const Duration(seconds: 2),
  }) : _provider = provider ?? const _FfiTrayProvider(),
       _linux = linux ?? Platform.isLinux,
       _host = (linux ?? Platform.isLinux)
           ? linuxHost ?? LinuxTrayHost()
           : null;

  final DesktopTrayNativeProvider _provider;
  final bool _linux;
  final LinuxTrayHostMonitor? _host;
  final Duration registrationTimeout;
  final Duration retryDelay;
  final _availability = StreamController<bool>.broadcast();
  final _actions = StreamController<DesktopTrayAction>.broadcast(sync: true);
  final _retiring = <DesktopTrayNativeHandle>[];
  StreamSubscription<bool>? _hostChanges;
  DesktopTrayNativeHandle? _native;
  DesktopTrayMenu _menu = const DesktopTrayMenu(
    title: '听泊 · Tuneberth',
    isPlaying: false,
    canTogglePlayback: false,
    canGoPrevious: false,
    canGoNext: false,
  );
  DesktopTrayMenu? _appliedMenu;
  Future<void> _tail = Future.value();
  Future<void>? _closing;
  Timer? _retry;
  bool _initialized = false;
  bool _hostAvailable = true;
  bool _available = false;
  bool _stopped = false;
  int _generation = 0;
  int? _nativeGeneration;

  @override
  bool get available => _available;
  @override
  Stream<bool> get availability => _availability.stream;
  @override
  Stream<DesktopTrayAction> get actions => _actions.stream;

  void _publish(bool value) {
    if (_available == value) return;
    _available = value;
    if (!_availability.isClosed) _availability.add(value);
  }

  Future<void> _enqueue(Future<void> Function() action) {
    final task = _tail.then((_) => action());
    _tail = task.then<void>((_) {}, onError: (Object _) {});
    return task;
  }

  @override
  Future<void> initialize() {
    if (_stopped) return Future.error(StateError('桌面托盘已关闭'));
    return _enqueue(() async {
      if (_stopped) throw StateError('桌面托盘已关闭');
      if (_host != null) {
        _hostAvailable = _host.available;
        _hostChanges ??= _host.availability.listen(
          (value) {
            if (_stopped) return;
            _hostAvailable = value && _host.available;
            if (!_hostAvailable) {
              // Withdraw availability and callback authority synchronously,
              // before waiting for an already accepted native operation.
              _generation++;
              _publish(false);
            }
            unawaited(_enqueue(_reconcile).catchError((Object _) {}));
          },
          onError: (Object _) {
            if (_stopped) return;
            _hostAvailable = false;
            _generation++;
            _publish(false);
            unawaited(_enqueue(_reconcile).catchError((Object _) {}));
          },
        );
        await _host.initialize();
        _hostAvailable = _host.available;
      }
      _initialized = true;
      await _reconcile();
    });
  }

  @override
  Future<void> update(DesktopTrayMenu menu) {
    if (_stopped) return Future.error(StateError('桌面托盘已关闭'));
    _menu = menu;
    return _enqueue(() async {
      if (_stopped) return;
      if (_initialized) await _reconcile();
    });
  }

  void _retireActive() {
    final handle = _native;
    if (handle != null) _retiring.add(handle);
    _native = null;
    _nativeGeneration = null;
    _appliedMenu = null;
    _generation++;
  }

  Future<void> _drainRetiring() async {
    while (_retiring.isNotEmpty) {
      await _retiring.first.close();
      _retiring.removeAt(0);
    }
  }

  Future<void> _reconcile() async {
    if (!_initialized || _stopped) return;
    try {
      if (!_hostAvailable || !_provider.supported) {
        _publish(false);
        _retireActive();
        await _drainRetiring();
        return;
      }
      await _drainRetiring();
      if (_native != null && _nativeGeneration != _generation) {
        _retireActive();
        await _drainRetiring();
      }
      if (_native == null) {
        final generation = ++_generation;
        final handle = await _provider.create((action) {
          if (!_stopped &&
              _available &&
              generation == _generation &&
              (_host?.available ?? true) &&
              _menu.allows(action)) {
            _actions.add(action);
          }
        });
        _native = handle;
        _nativeGeneration = generation;
        // The already queued final close owns destruction after this admitted
        // operation returns. Do not attach its cleanup failure to this update.
        if (_stopped) return;
        if (!_hostAvailable || generation != _generation) {
          _retireActive();
          await _drainRetiring();
          return;
        }
      }
      final generation = _generation;
      if (_appliedMenu != _menu) {
        final menu = _menu;
        await _native!.update(menu);
        _appliedMenu = menu;
      }
      if (_stopped) return;
      if (!_hostAvailable || generation != _generation) {
        _retireActive();
        await _drainRetiring();
        return;
      }
      if (_linux && !await _confirmRegistration(generation)) {
        if (_stopped) return;
        if (!_hostAvailable || generation != _generation) {
          _retireActive();
          await _drainRetiring();
          return;
        }
        throw StateError('桌面面板尚未确认托盘图标');
      }
      if (!_stopped && _hostAvailable && generation == _generation) {
        _retry?.cancel();
        _retry = null;
        _publish(true);
      } else {
        _retireActive();
        await _drainRetiring();
      }
    } catch (error, stack) {
      _publish(false);
      _retireActive();
      try {
        await _drainRetiring();
      } catch (_) {
        // Preserve the original operation error and the exact retirement.
      }
      _scheduleRetry();
      Error.throwWithStackTrace(error, stack);
    }
  }

  Future<bool> _confirmRegistration(int generation) async {
    final identifier = _native?.linuxIdentifier;
    if (identifier == null || identifier.isEmpty) return false;
    final elapsed = Stopwatch()..start();
    do {
      if (_stopped || !_hostAvailable || generation != _generation) {
        return false;
      }
      if (await _host!.confirmRegisteredItem(identifier)) return true;
      if (elapsed.elapsed >= registrationTimeout) return false;
      await Future<void>.delayed(const Duration(milliseconds: 25));
    } while (true);
  }

  void _scheduleRetry() {
    if (_stopped ||
        !_initialized ||
        !_hostAvailable ||
        _retry != null ||
        retryDelay <= Duration.zero) {
      return;
    }
    _retry = Timer(retryDelay, () {
      _retry = null;
      if (!_stopped) {
        unawaited(_enqueue(_reconcile).catchError((Object _) {}));
      }
    });
  }

  @override
  Future<void> close() {
    _stopped = true;
    _generation++;
    _publish(false);
    _retry?.cancel();
    _retry = null;
    return _closing ??= _enqueue(_close)
        .catchError((Object error, StackTrace stack) {
          _closing = null;
          Error.throwWithStackTrace(error, stack);
        });
  }

  Future<void> _close() async {
    _retireActive();
    await _drainRetiring();
    await _hostChanges?.cancel();
    _hostChanges = null;
    await _host?.close();
    if (!_availability.isClosed) await _availability.close();
    if (!_actions.isClosed) await _actions.close();
  }
}

final class _FfiTrayProvider implements DesktopTrayNativeProvider {
  const _FfiTrayProvider();
  static int _nextIdentifier = 0;
  @override
  bool get supported => native.TrayManager.instance.isSupported();
  @override
  Future<DesktopTrayNativeHandle> create(
    void Function(DesktopTrayAction) onAction,
  ) async {
    final icon = native.TrayIcon.createWithIdentifier(
      'tuneberth-$pid-${++_nextIdentifier}',
    );
    if (icon == null) throw StateError('桌面托盘无法创建');
    return _FfiTrayHandle(icon, onAction);
  }
}

final class _FfiTrayHandle implements DesktopTrayNativeHandle {
  _FfiTrayHandle(this._icon, this._onAction);
  final native.TrayIcon _icon;
  final void Function(DesktopTrayAction) _onAction;
  final _items = <native.MenuItem>[];
  final _itemListeners = <native.MenuItem, native.ListenerId>{};
  final _released = <String>{};
  native.Menu? _menu;
  native.Image? _image;
  native.ListenerId? _iconListener;
  DesktopTrayMenu? _snapshot;
  bool _active = true;

  @override
  String? get linuxIdentifier => _icon.identifier;

  void _emit(DesktopTrayAction action) {
    // NativeCallbacks.deliverEvent retains borrowed payload handles until its
    // Future settles. Emit in the next event turn, after that ACK, so a caller
    // can rebuild menus or close the tray without mutating an active callback.
    Timer.run(() {
      if (_active && (_snapshot?.allows(action) ?? false)) _onAction(action);
    });
  }

  native.MenuItem _item(String label, [DesktopTrayAction? action]) {
    final item = native.MenuItem.createWithLabelAndType(
      label,
      native.MenuItemType.normal,
    );
    if (item == null) throw StateError('桌面托盘菜单无法创建');
    _items.add(item);
    if (action != null) {
      final listener = item.addListener((event) {
        if (_active && event is native.MenuItemClickedEvent) _emit(action);
      });
      _itemListeners[item] = listener;
    }
    _menu!.addItem(item);
    return item;
  }

  @override
  Future<void> update(DesktopTrayMenu menu) async {
    if (!_active) throw StateError('桌面托盘已退休');
    _snapshot = menu;
    if (_image == null) {
      _image = native.ImageAsset.fromAsset('assets/images/app_icon.png');
      if (_image == null) throw StateError('桌面托盘图标无法读取');
      _icon.icon = _image;
      _iconListener = _icon.addListener((event) {
        if (_active &&
            (event is native.TrayIconClickedEvent ||
                event is native.TrayIconDoubleClickedEvent)) {
          _emit(DesktopTrayAction.show);
        }
      });
    }
    if (_menu == null) {
      _menu = native.Menu.create();
      if (_menu == null) throw StateError('桌面托盘菜单无法创建');
      _item('听泊 · Tuneberth').isEnabled = false;
      _menu!.addSeparator();
      _item('显示听泊', DesktopTrayAction.show);
      _item('播放', DesktopTrayAction.togglePlayback);
      _item('上一首', DesktopTrayAction.previous);
      _item('下一首', DesktopTrayAction.next);
      _menu!.addSeparator();
      _item('退出听泊', DesktopTrayAction.exit);
      _icon.setContextMenu(_menu);
      _icon.setContextMenuTrigger(native.ContextMenuTrigger.rightClicked);
    }
    final title = String.fromCharCodes(
      menu.title.replaceAll(RegExp(r'[\r\n\u0000]'), ' ').runes.take(60),
    );
    _items[0].label = title.isEmpty ? '听泊 · Tuneberth' : title;
    _items[2]
      ..label = menu.isPlaying ? '暂停' : '播放'
      ..isEnabled = menu.allows(DesktopTrayAction.togglePlayback);
    _items[3].isEnabled = menu.allows(DesktopTrayAction.previous);
    _items[4].isEnabled = menu.allows(DesktopTrayAction.next);
    _items[5]
      ..label = menu.exiting ? '正在退出…' : '退出听泊'
      ..isEnabled = menu.allows(DesktopTrayAction.exit);
    _icon.setTooltip(title.isEmpty ? '听泊 · Tuneberth' : title);
    if (!_icon.setVisible(true)) throw StateError('桌面托盘图标未能显示');
    if (!Platform.isLinux && !_icon.isVisible()) {
      throw StateError('系统尚未确认桌面托盘图标');
    }
  }

  void _once(String resource, void Function() release) {
    if (_released.contains(resource)) return;
    release();
    _released.add(resource);
  }

  @override
  Future<void> close() async {
    _active = false;
    _once('icon-listener', () {
      if (_iconListener != null) _icon.removeListener(_iconListener!);
    });
    var listenerIndex = 0;
    for (final entry in _itemListeners.entries) {
      _once(
        'item-listener-${listenerIndex++}',
        () => entry.key.removeListener(entry.value),
      );
    }
    _once('close-menu', () => _icon.closeContextMenu());
    _once('detach-menu', () => _icon.setContextMenu(null));
    _once('hide', () => _icon.setVisible(false));
    _once('menu-clear', () => _menu?.clear());
    for (var index = 0; index < _items.length; index++) {
      _once('item-$index', _items[index].dispose);
    }
    _once('menu', () => _menu?.dispose());
    _once('icon', _icon.dispose);
    _once('image', () => _image?.dispose());
  }
}
