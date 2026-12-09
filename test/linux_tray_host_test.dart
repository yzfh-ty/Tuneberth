import 'dart:async';
import 'dart:io';

import 'package:dbus/dbus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/core/platform/linux_tray_host.dart';

class _Watcher extends DBusObject {
  _Watcher({this.interface = 'org.kde.StatusNotifierWatcher'})
    : super(DBusObjectPath('/StatusNotifierWatcher'));
  final String interface;
  bool hasHost = false;
  DBusValue? hostValue;
  DBusValue? itemsValue;
  final items = <String>[];
  Completer<void>? hostGate;
  Completer<void>? hostReached;
  int reads = 0;
  @override
  Future<DBusMethodResponse> getProperty(String interface, String name) async {
    if (interface != this.interface) {
      return DBusMethodErrorResponse.unknownInterface();
    }
    if (name == 'IsStatusNotifierHostRegistered') {
      reads++;
      final value = hostValue ?? DBusBoolean(hasHost);
      final gate = hostGate;
      hostGate = null;
      if (hostReached != null && !hostReached!.isCompleted) {
        hostReached!.complete();
      }
      await gate?.future;
      return DBusGetPropertyResponse(value);
    }
    if (name == 'RegisteredStatusNotifierItems') {
      return DBusGetPropertyResponse(itemsValue ?? DBusArray.string(items));
    }
    return DBusMethodErrorResponse.unknownProperty();
  }

  Future<void> setHasHost(bool value) async {
    hasHost = value;
    await emitPropertiesChanged(
      interface,
      changedProperties: {'IsStatusNotifierHostRegistered': DBusBoolean(value)},
    );
  }
}

class _Item extends DBusObject {
  _Item(this.id) : super(DBusObjectPath('/StatusNotifierItem'));
  final String id;
  Completer<void>? gate;
  int reads = 0;
  @override
  Future<DBusMethodResponse> getProperty(String interface, String name) async {
    if (interface != 'org.kde.StatusNotifierItem' || name != 'Id') {
      return DBusMethodErrorResponse.unknownProperty();
    }
    reads++;
    await gate?.future;
    return DBusGetPropertyResponse(DBusString(id));
  }
}

class _CloseClient extends DBusClient {
  _CloseClient(super.address);
  bool failClose = false;
  int closes = 0;
  @override
  Future<void> close() async {
    closes++;
    if (failClose) throw StateError('Connection close unconfirmed');
    await super.close();
  }
}

class _FailedClient extends _CloseClient {
  _FailedClient(super.address);
  @override
  Future<void> ping([String destination = 'org.freedesktop.DBus']) async {
    throw StateError('Connection establishment rejected');
  }
}

Future<void> _until(bool Function() condition) async {
  final elapsed = Stopwatch()..start();
  while (!condition() && elapsed.elapsed < const Duration(seconds: 3)) {
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  expect(condition(), isTrue, reason: 'Expected the host protocol observation');
}

void main() {
  group(
    'Linux SNI protocol with a real D-Bus test server',
    _registerTests,
    // The dbus 0.7.15 server uses RawSocket.readMessage/sendMessage even for
    // TCP connections. Dart does not support either operation on Windows.
    // Keep the Unix-socket protocol coverage on supported hosts; Windows tray
    // behavior has separate native tray tests.
    skip: Platform.isWindows
        ? 'The D-Bus test server requires socket message APIs unsupported on Windows.'
        : false,
  );
}

void _registerTests() {
  late DBusServer server;
  late DBusAddress address;
  late List<DBusClient> peers;
  late LinuxTrayHost host;
  late _CloseClient hostClient;

  setUp(() async {
    server = DBusServer();
    address = await server.listenAddress(
      DBusAddress.unix(dir: Directory.systemTemp),
    );
    peers = [];
    hostClient = _CloseClient(address);
    host = LinuxTrayHost(
      clientFactory: () => hostClient,
      pollInterval: Duration.zero,
      callTimeout: const Duration(milliseconds: 300),
    );
  });
  tearDown(() async {
    hostClient.failClose = false;
    await host.close();
    for (final peer in peers) {
      await peer.close();
    }
    await server.close();
  });

  Future<DBusClient> expose(DBusObject object, String name) async {
    final peer = DBusClient(address);
    peers.add(peer);
    await peer.registerObject(object);
    await peer.requestName(name);
    return peer;
  }

  test('a real bus or watcher without a panel is unavailable; host signals recover it', () async {
    final changes = <bool>[];
    host.availability.listen(changes.add);
    await host.initialize();
    expect(host.available, isFalse);
    final watcher = _Watcher();
    final peer = await expose(watcher, LinuxTrayHost.watcherNames.first);
    await _until(() => watcher.reads > 0);
    expect(host.available, isFalse);
    watcher.hasHost = true;
    await watcher.emitSignal(watcher.interface, 'StatusNotifierHostRegistered');
    await _until(() => host.available);
    expect(changes, [true]);
    await watcher.setHasHost(false);
    await _until(() => !host.available);
    await watcher.setHasHost(true);
    await _until(() => host.available);
    await peer.releaseName(LinuxTrayHost.watcherNames.first);
    await _until(() => !host.available);
    await peer.requestName(LinuxTrayHost.watcherNames.first);
    await _until(() => host.available);
  });

  test('wrong property types cannot advertise a usable panel', () async {
    final watcher = _Watcher()..hostValue = const DBusString('true');
    await expose(watcher, LinuxTrayHost.watcherNames.first);
    await host.initialize();
    expect(host.available, isFalse);
    watcher.hostValue = null;
    await watcher.setHasHost(true);
    await _until(() => host.available);
  });

  test('a Canonical watcher can expose its own protocol interface', () async {
    final watcher = _Watcher(interface: LinuxTrayHost.watcherNames.last)
      ..hasHost = true;
    await expose(watcher, LinuxTrayHost.watcherNames.last);
    await host.initialize();
    expect(host.available, isTrue);
    await watcher.setHasHost(false);
    await _until(() => !host.available);
  });

  test(
    'an old peer positive read cannot survive watcher ownership replacement',
    () async {
      final gate = Completer<void>();
      final watcher = _Watcher()
        ..hasHost = true
        ..hostGate = gate
        ..hostReached = Completer<void>();
      final oldPeer = await expose(watcher, LinuxTrayHost.watcherNames.first);
      final changes = <bool>[];
      host.availability.listen(changes.add);
      final initialization = host.initialize();
      await watcher.hostReached!.future;
      await oldPeer.releaseName(LinuxTrayHost.watcherNames.first);
      final replacement = _Watcher();
      await expose(replacement, LinuxTrayHost.watcherNames.first);
      gate.complete();
      await initialization;
      expect(changes, isNot(contains(true)));
    },
  );

  test(
    'Canonical ownership with the KDE interface uses the real signal sender',
    () async {
      final watcher = _Watcher()..hasHost = true;
      await expose(watcher, LinuxTrayHost.watcherNames.last);
      final changes = <bool>[];
      host.availability.listen(changes.add);
      await host.initialize();
      expect(host.available, isTrue);
      final imposter = _Watcher();
      await expose(imposter, 'com.example.Imposter');
      final before = watcher.reads;
      await imposter.setHasHost(false);
      await _until(() => watcher.reads > before);
      expect(host.available, isTrue);
      expect(changes, [true]);
      await watcher.setHasHost(false);
      await _until(() => !host.available);
      await watcher.setHasHost(true);
      await _until(() => host.available);
    },
  );

  test(
    'registration requires the selected current SNI Id in the watcher list',
    () async {
      final changes = <bool>[];
      host.availability.listen(changes.add);
      final watcher = _Watcher()..hasHost = true;
      await expose(watcher, LinuxTrayHost.watcherNames.first);
      await host.initialize();
      expect(await host.confirmRegisteredItem('current-item'), isFalse);
      final item = _Item('current-item');
      final itemPeer = await expose(item, 'org.kde.StatusNotifierItem-123-1');
      watcher.items.add('${itemPeer.uniqueName}/StatusNotifierItem');
      final before = changes.length;
      await watcher.emitPropertiesChanged(
        watcher.interface,
        changedProperties: {
          'RegisteredStatusNotifierItems': DBusArray.string(watcher.items),
        },
      );
      await _until(() => changes.length > before);
      expect(changes, isNot(contains(false)));
      expect(host.available, isTrue);
      expect(await host.confirmRegisteredItem('old-item'), isFalse);
      expect(await host.confirmRegisteredItem('current-item'), isTrue);
      watcher.itemsValue = const DBusString('current-item');
      expect(await host.confirmRegisteredItem('current-item'), isFalse);
      watcher.itemsValue = null;
      await watcher.setHasHost(false);
      await _until(() => !host.available);
      expect(await host.confirmRegisteredItem('current-item'), isFalse);
    },
  );

  test('retirement drains a pending bounded item read and ignores later host signals', () async {
    final watcher = _Watcher()..hasHost = true;
    await expose(watcher, LinuxTrayHost.watcherNames.first);
    final gate = Completer<void>();
    final item = _Item('current-item')..gate = gate;
    final itemPeer = await expose(item, 'org.kde.StatusNotifierItem-123-1');
    watcher.items.add(itemPeer.uniqueName);
    await host.initialize();
    final checking = host.confirmRegisteredItem('current-item');
    await _until(() => item.reads > 0);
    final closing = host.close();
    expect(host.available, isFalse);
    await closing;
    expect(await checking, isFalse);
    gate.complete();
    await watcher.setHasHost(true);
    expect(host.available, isFalse);
  });

  test('failed final connection release retries that exact owner without reacquisition', () async {
    final watcher = _Watcher()..hasHost = true;
    await expose(watcher, LinuxTrayHost.watcherNames.first);
    await host.initialize();
    hostClient.failClose = true;
    await expectLater(host.close(), throwsStateError);
    expect(host.available, isFalse);
    expect(hostClient.closes, 1);
    await expectLater(host.initialize(), throwsStateError);
    hostClient.failClose = false;
    await host.close();
    expect(hostClient.closes, 2);
  });

  test(
    'failed transport initialization retains failed cleanup and can be retried',
    () async {
      await host.close();
      final failed = _FailedClient(address)..failClose = true;
      var creates = 0;
      host = LinuxTrayHost(
        clientFactory: () => ++creates == 1 ? failed : hostClient,
        pollInterval: Duration.zero,
      );
      await expectLater(host.initialize(), throwsStateError);
      expect(creates, 1);
      await expectLater(host.initialize(), throwsStateError);
      expect(creates, 1);
      failed.failClose = false;
      hostClient = _CloseClient(address);
      await host.initialize();
      expect(creates, 2);
      expect(host.available, isFalse);
    },
  );
}
