import 'dart:async';

import 'package:dbus/dbus.dart';

abstract interface class LinuxTrayHostMonitor {
  bool get available;
  Stream<bool> get availability;
  Future<void> initialize();
  Future<bool> confirmRegisteredItem(String identifier);
  Future<void> close();
}

/// Confirms a real SNI panel host, not merely a session bus or a local icon flag.
/// Notifications invalidate old confirmations before a new owner-bound read.
final class LinuxTrayHost implements LinuxTrayHostMonitor {
  LinuxTrayHost({
    DBusClient Function()? clientFactory,
    this.pollInterval = const Duration(seconds: 5),
    this.callTimeout = const Duration(seconds: 2),
  }) : _clientFactory = clientFactory ?? DBusClient.session;

  static const watcherNames = [
    'org.kde.StatusNotifierWatcher',
    'com.canonical.StatusNotifierWatcher',
  ];
  final DBusClient Function() _clientFactory;
  final Duration pollInterval;
  final Duration callTimeout;
  final _availability = StreamController<bool>.broadcast();
  final _confirmed = <String, bool>{};
  final _owners = <String, String>{};
  final _itemChecks = <Future<void>>{};
  final _subscriptions = <StreamSubscription<Object>>[];
  DBusClient? _client;
  Timer? _poll;
  Future<void>? _refreshing;
  Future<void>? _initializing;
  Future<void>? _closing;
  bool _available = false;
  bool _stopped = false;
  bool _initialized = false;
  bool _again = false;
  bool _transportFailed = false;
  bool _resetting = false;
  int _revision = 0;

  @override
  bool get available => _available;
  @override
  Stream<bool> get availability => _availability.stream;

  void _publish(bool value) {
    if (_available == value) return;
    _available = value;
    if (!_availability.isClosed) _availability.add(value);
  }

  void _invalidate([String? name]) {
    if (_stopped || _resetting) return;
    _revision++;
    if (name == null) {
      _confirmed.clear();
      _owners.clear();
    } else {
      _confirmed[name] = false;
      _owners.remove(name);
    }
    _publish(_confirmed.values.any((value) => value));
    unawaited(_refresh());
  }

  void _hostSignal(DBusSignal signal) {
    if (_stopped || _resetting) return;
    final names = _owners.entries
        .where((entry) => entry.value == signal.sender)
        .map((entry) => entry.key)
        .toList();
    if (names.isEmpty) {
      // An arbitrary local process cannot assert panel health with a signal.
      // A notification before initial observation merely requests a reread.
      unawaited(_refresh());
    } else {
      for (final name in names) {
        _invalidate(name);
      }
    }
  }

  void _itemSignal(DBusSignal signal) {
    if (_stopped ||
        _resetting ||
        !_available ||
        !_owners.values.contains(signal.sender)) {
      return;
    }
    // Item changes ask the tray to recheck its own registration. They do not
    // revoke panel health: creating our icon can itself change this property.
    _availability.add(true);
  }

  @override
  Future<void> initialize() {
    if (_stopped) return Future.error(StateError('托盘宿主检测已关闭'));
    return _initializing ??= _initialize().whenComplete(() {
      _initializing = null;
    });
  }

  Future<void> _initialize() async {
    if (_transportFailed && _client != null) {
      _resetting = true;
      _revision++;
      _publish(false);
      _poll?.cancel();
      _poll = null;
      try {
        await _refreshing;
        await _releaseConnection();
        _transportFailed = false;
      } finally {
        _resetting = false;
      }
    }
    if (!_initialized) {
      final client = _clientFactory();
      _client = client;
      try {
        // DBusSignalStream installs AddMatch asynchronously. Establish the
        // transport first so an unavailable bus is an observed initialize
        // failure rather than an unhandled AddMatch Future.
        await client.ping().timeout(callTimeout);
        if (_stopped) throw StateError('托盘宿主检测已关闭');
      } catch (error, stack) {
        _transportFailed = true;
        try {
          await _releaseConnection();
        } catch (_) {
          // Preserve the failed connection until its exact close is retried.
        }
        Error.throwWithStackTrace(error, stack);
      }
      // Install before connecting/querying, so a restart during initial reads
      // invalidates the exact observations that were issued to the old peer.
      _subscriptions.add(
        client.nameOwnerChanged.listen((event) {
          if (watcherNames.contains(event.name)) _invalidate(event.name);
        }, onError: (Object _) => _invalidate()),
      );
      for (final name in watcherNames) {
        _subscriptions.add(
          DBusSignalStream(
            client,
            path: DBusObjectPath('/StatusNotifierWatcher'),
            interface: name,
          ).listen((signal) {
            if (signal.name == 'StatusNotifierHostRegistered' ||
                signal.name == 'StatusNotifierHostUnregistered') {
              _hostSignal(signal);
            } else if (signal.name == 'StatusNotifierItemRegistered' ||
                signal.name == 'StatusNotifierItemUnregistered') {
              _itemSignal(signal);
            }
          }, onError: (Object _) => _invalidate()),
        );
      }
      _subscriptions.add(
        DBusSignalStream(
          client,
          path: DBusObjectPath('/StatusNotifierWatcher'),
          interface: 'org.freedesktop.DBus.Properties',
          name: 'PropertiesChanged',
        ).listen((signal) {
          if (signal.signature == DBusSignature('sa{sv}as')) {
            final name = signal.values.first.asString();
            if (!watcherNames.contains(name)) return;
            final changed = signal.values[1].asStringVariantDict();
            final invalidated = signal.values[2].asStringArray();
            if (changed.containsKey('IsStatusNotifierHostRegistered') ||
                invalidated.contains('IsStatusNotifierHostRegistered')) {
              _hostSignal(signal);
            } else if (changed.containsKey('RegisteredStatusNotifierItems') ||
                invalidated.contains('RegisteredStatusNotifierItems')) {
              _itemSignal(signal);
            }
          }
        }, onError: (Object _) => _invalidate()),
      );
      _initialized = true;
      if (pollInterval > Duration.zero) {
        _poll = Timer.periodic(pollInterval, (_) => unawaited(_refresh()));
      }
    }
    await _refresh();
    if (_stopped) throw StateError('托盘宿主检测已关闭');
    if (_transportFailed) throw StateError('系统托盘连接暂不可用');
  }

  Future<void> _refresh() {
    if (_stopped || _resetting || _client == null) return Future.value();
    _again = true;
    return _refreshing ??= _readUntilCurrent().whenComplete(() {
      _refreshing = null;
    });
  }

  Future<void> _readUntilCurrent() async {
    while (_again && !_stopped) {
      _again = false;
      final revision = _revision;
      final readings = <String, _HostReading>{};
      for (final name in watcherNames) {
        readings[name] = await _readHost(name);
        if (_stopped || revision != _revision) break;
      }
      if (!_stopped && revision == _revision) {
        _confirmed
          ..clear()
          ..addEntries(
            readings.entries.map(
              (entry) => MapEntry(entry.key, entry.value.available),
            ),
          );
        _owners
          ..clear()
          ..addEntries(
            readings.entries
                .where((entry) => entry.value.owner != null)
                .map((entry) => MapEntry(entry.key, entry.value.owner!)),
          );
        _publish(_confirmed.values.any((value) => value));
      } else if (!_stopped) {
        _again = true;
      }
    }
  }

  Future<_HostReading> _readHost(String name) async {
    try {
      final client = _client!;
      final owner = await client.getNameOwner(name).timeout(callTimeout);
      _transportFailed = false;
      if (owner == null) return const _HostReading(false, null);
      DBusValue? value;
      for (final interface in {name, watcherNames.first}) {
        try {
          value =
              await DBusRemoteObject(
                    client,
                    name: owner,
                    path: DBusObjectPath('/StatusNotifierWatcher'),
                  )
                  .getProperty(interface, 'IsStatusNotifierHostRegistered')
                  .timeout(callTimeout);
          break;
        } catch (_) {
          // Canonical watchers can expose the KDE protocol interface.
        }
      }
      if (value is! DBusBoolean || !value.value) {
        return _HostReading(false, owner);
      }
      final currentOwner = await client.getNameOwner(name).timeout(callTimeout);
      return _HostReading(currentOwner == owner, currentOwner);
    } catch (_) {
      _transportFailed = true;
      return const _HostReading(false, null);
    }
  }

  @override
  Future<bool> confirmRegisteredItem(String identifier) {
    if (_stopped || !_available) return Future.value(false);
    final completion = Completer<void>();
    _itemChecks.add(completion.future);
    return _confirmItem(identifier).whenComplete(() {
      _itemChecks.remove(completion.future);
      completion.complete();
    });
  }

  Future<bool> _confirmItem(String identifier) async {
    final revision = _revision;
    final elapsed = Stopwatch()..start();
    Future<T> bounded<T>(Future<T> Function() read) {
      final remaining = callTimeout - elapsed.elapsed;
      if (remaining <= Duration.zero) {
        return Future.error(TimeoutException('Tray item confirmation'));
      }
      return read().timeout(remaining);
    }

    for (final name in watcherNames) {
      final owner = _owners[name];
      if (owner == null || _confirmed[name] != true) continue;
      try {
        DBusValue? value;
        for (final interface in {name, watcherNames.first}) {
          try {
            value = await bounded(
              () => DBusRemoteObject(
                _client!,
                name: owner,
                path: DBusObjectPath('/StatusNotifierWatcher'),
              ).getProperty(interface, 'RegisteredStatusNotifierItems'),
            );
            break;
          } catch (_) {}
        }
        if (value is! DBusArray ||
            value.childSignature != DBusSignature('s') ||
            value.children.length > 256) {
          continue;
        }
        for (final item in value.children) {
          if (_stopped ||
              revision != _revision ||
              elapsed.elapsed >= callTimeout) {
            return false;
          }
          final address = item.asString();
          final separator = address.indexOf('/');
          final peer = separator < 0
              ? address
              : address.substring(0, separator);
          final path = separator < 0
              ? '/StatusNotifierItem'
              : address.substring(separator);
          if (peer.isEmpty || path != '/StatusNotifierItem') continue;
          try {
            final id = await bounded(
              () => DBusRemoteObject(
                _client!,
                name: peer,
                path: DBusObjectPath(path),
              ).getProperty('org.kde.StatusNotifierItem', 'Id'),
            );
            if (id is DBusString &&
                id.value == identifier &&
                !_stopped &&
                revision == _revision &&
                await bounded(() => _client!.getNameOwner(name)) == owner) {
              return true;
            }
          } catch (_) {}
        }
      } catch (_) {}
    }
    return false;
  }

  @override
  Future<void> close() {
    _stopped = true;
    _revision++;
    _publish(false);
    _poll?.cancel();
    _poll = null;
    return _closing ??= _close().catchError((Object error, StackTrace stack) {
      _closing = null;
      Error.throwWithStackTrace(error, stack);
    });
  }

  Future<void> _close() async {
    await _initializing?.catchError((Object _) {});
    await _refreshing;
    await Future.wait(_itemChecks.toList());
    await _releaseConnection();
    if (!_availability.isClosed) await _availability.close();
  }

  Future<void> _releaseConnection() async {
    while (_subscriptions.isNotEmpty) {
      await _subscriptions.first.cancel();
      _subscriptions.removeAt(0);
    }
    await _client?.close();
    _client = null;
    _initialized = false;
    _confirmed.clear();
    _owners.clear();
  }
}

final class _HostReading {
  const _HostReading(this.available, this.owner);
  final bool available;
  final String? owner;
}
