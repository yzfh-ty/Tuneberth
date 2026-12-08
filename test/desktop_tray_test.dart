import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/core/platform/desktop_tray.dart';
import 'package:tuneberth/core/platform/linux_tray_host.dart';
import 'package:tuneberth/core/platform/native_desktop_tray.dart';

const _playing = DesktopTrayMenu(
  title: 'Current song',
  isPlaying: true,
  canTogglePlayback: true,
  canGoPrevious: false,
  canGoNext: true,
);
const _idle = DesktopTrayMenu(
  title: 'No song',
  isPlaying: false,
  canTogglePlayback: false,
  canGoPrevious: false,
  canGoNext: false,
);

class _Handle implements DesktopTrayNativeHandle {
  _Handle(this.callback, this.linuxIdentifier);
  final void Function(DesktopTrayAction) callback;
  @override
  final String? linuxIdentifier;
  final menus = <DesktopTrayMenu>[];
  Completer<void>? updateGate;
  bool failUpdate = false;
  bool failClose = false;
  bool closed = false;
  int closes = 0;
  @override
  Future<void> update(DesktopTrayMenu menu) async {
    menus.add(menu);
    await updateGate?.future;
    if (failUpdate) throw StateError('Native menu rejected');
  }

  @override
  Future<void> close() async {
    closes++;
    if (failClose) throw StateError('Native destruction unconfirmed');
    closed = true;
  }
}

class _Provider implements DesktopTrayNativeProvider {
  final handles = <_Handle>[];
  Completer<void>? createGate;
  bool failCreate = false;
  @override
  bool supported = true;
  @override
  Future<DesktopTrayNativeHandle> create(
    void Function(DesktopTrayAction) onAction,
  ) async {
    if (failCreate) throw StateError('Native creation rejected');
    final handle = _Handle(onAction, 'item-${handles.length}');
    handles.add(handle);
    await createGate?.future;
    return handle;
  }
}

class _Host implements LinuxTrayHostMonitor {
  final changes = StreamController<bool>.broadcast(sync: true);
  final checks = <String>[];
  bool registered = true;
  bool failClose = false;
  int closes = 0;
  @override
  bool available = true;
  @override
  Stream<bool> get availability => changes.stream;
  @override
  Future<void> initialize() async {}
  @override
  Future<bool> confirmRegisteredItem(String identifier) async {
    checks.add(identifier);
    return registered && available;
  }

  void setAvailable(bool value) {
    available = value;
    changes.add(value);
  }

  @override
  Future<void> close() async {
    closes++;
    if (failClose) throw StateError('Bus close unconfirmed');
    await changes.close();
  }
}

Future<void> _turn() => Future<void>.delayed(Duration.zero);

Future<void> _until(bool Function() condition) async {
  final elapsed = Stopwatch()..start();
  while (!condition() && elapsed.elapsed < const Duration(seconds: 3)) {
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  expect(condition(), isTrue);
}

void main() {
  test(
    'native creation recovers automatically after a transient failure',
    () async {
      final provider = _Provider()..failCreate = true;
      final tray = NativeDesktopTray(
        provider: provider,
        linux: false,
        retryDelay: const Duration(milliseconds: 20),
      );
      await expectLater(tray.initialize(), throwsStateError);
      provider.failCreate = false;
      await _until(() => tray.available);
      expect(provider.handles, hasLength(1));
      await tray.close();
    },
  );

  test('Linux item notifications revalidate registration without revoking a healthy owner', () async {
    final host = _Host();
    final provider = _Provider();
    final tray = NativeDesktopTray(
      provider: provider,
      linuxHost: host,
      linux: true,
      registrationTimeout: Duration.zero,
      retryDelay: Duration.zero,
    );
    await tray.initialize();
    final owner = provider.handles.single;
    host.setAvailable(true);
    await tray.initialize();
    expect(provider.handles, [owner]);
    expect(owner.closed, isFalse);
    host.registered = false;
    host.setAvailable(true);
    await _until(() => !tray.available && owner.closed);
    host.registered = true;
    host.setAvailable(true);
    await _until(() => tray.available);
    expect(provider.handles, hasLength(2));
    await tray.close();
  });

  test(
    'value snapshots compare fully and suppress unavailable transport actions',
    () {
      const same = DesktopTrayMenu(
        title: 'Current song',
        isPlaying: true,
        canTogglePlayback: true,
        canGoPrevious: false,
        canGoNext: true,
      );
      expect(_playing, same);
      expect(_playing.hashCode, same.hashCode);
      expect(_idle.allows(DesktopTrayAction.show), isTrue);
      expect(_idle.allows(DesktopTrayAction.togglePlayback), isFalse);
      const exiting = DesktopTrayMenu(
        title: '',
        isPlaying: true,
        canTogglePlayback: true,
        canGoPrevious: true,
        canGoNext: true,
        exiting: true,
      );
      expect(exiting.allows(DesktopTrayAction.exit), isFalse);
      expect(exiting.allows(DesktopTrayAction.next), isFalse);
    },
  );

  test(
    'one owner receives the latest menu, deduplicates updates and gates clicks',
    () async {
      final provider = _Provider();
      final tray = NativeDesktopTray(provider: provider, linux: false);
      final actions = <DesktopTrayAction>[];
      final changes = <bool>[];
      tray.actions.listen(actions.add);
      tray.availability.listen(changes.add);
      await tray.update(_playing);
      expect(provider.handles, isEmpty);
      await tray.initialize();
      await tray.initialize();
      await tray.update(_playing);
      expect(provider.handles, hasLength(1));
      final handle = provider.handles.single;
      expect(handle.menus, [_playing]);
      for (final action in DesktopTrayAction.values) {
        handle.callback(action);
      }
      expect(actions, [
        DesktopTrayAction.show,
        DesktopTrayAction.togglePlayback,
        DesktopTrayAction.next,
        DesktopTrayAction.exit,
      ]);
      await tray.update(_idle);
      handle.callback(DesktopTrayAction.next);
      expect(actions, hasLength(4));
      await tray.close();
      handle.callback(DesktopTrayAction.show);
      expect(actions, hasLength(4));
      expect(changes, [true, false]);
      expect(handle.closes, 1);
      await tray.close();
      expect(handle.closes, 1);
    },
  );

  test(
    'creation failure is retryable and unsupported hosts create no icon',
    () async {
      final provider = _Provider()..supported = false;
      final tray = NativeDesktopTray(
        provider: provider,
        linux: false,
        retryDelay: Duration.zero,
      );
      await tray.initialize();
      expect(tray.available, isFalse);
      expect(provider.handles, isEmpty);
      provider
        ..supported = true
        ..failCreate = true;
      await expectLater(tray.initialize(), throwsStateError);
      provider.failCreate = false;
      await tray.initialize();
      expect(tray.available, isTrue);
      await tray.close();
    },
  );

  test(
    'close drains an accepted creation and retires its late returned owner',
    () async {
      final provider = _Provider()..createGate = Completer<void>();
      final tray = NativeDesktopTray(provider: provider, linux: false);
      final starting = tray.initialize();
      await _turn();
      var closed = false;
      final closing = tray.close().then((_) => closed = true);
      expect(closed, isFalse);
      expect(tray.available, isFalse);
      provider.createGate!.complete();
      await starting;
      await closing;
      expect(provider.handles.single.closed, isTrue);
      expect(provider.handles.single.menus, isEmpty);
      await expectLater(tray.initialize(), throwsStateError);
      await expectLater(tray.update(_playing), throwsStateError);
    },
  );

  test(
    'menu failure keeps its unconfirmed retirement and blocks replacement',
    () async {
      final provider = _Provider();
      final tray = NativeDesktopTray(
        provider: provider,
        linux: false,
        retryDelay: Duration.zero,
      );
      await tray.initialize();
      final failed = provider.handles.single
        ..failUpdate = true
        ..failClose = true;
      await expectLater(tray.update(_playing), throwsStateError);
      expect(tray.available, isFalse);
      await expectLater(tray.initialize(), throwsStateError);
      expect(provider.handles, hasLength(1));
      failed.failClose = false;
      await tray.initialize();
      expect(failed.closed, isTrue);
      expect(provider.handles, hasLength(2));
      expect(provider.handles.last.menus, [_playing]);
      expect(tray.available, isTrue);
      await tray.close();
    },
  );

  test(
    'close waits for an accepted update and retries exact failed destruction',
    () async {
      final provider = _Provider();
      final tray = NativeDesktopTray(provider: provider, linux: false);
      final actions = <DesktopTrayAction>[];
      tray.actions.listen(actions.add);
      await tray.initialize();
      final handle = provider.handles.single
        ..updateGate = Completer<void>()
        ..failClose = true;
      final updating = tray.update(_playing);
      await _turn();
      final closing = tray.close();
      final expectedFailure = expectLater(closing, throwsStateError);
      handle.callback(DesktopTrayAction.show);
      expect(actions, isEmpty);
      expect(handle.closes, 0);
      handle.updateGate!.complete();
      await updating;
      await expectedFailure;
      handle.failClose = false;
      await tray.close();
      expect(handle.closes, 2);
      expect(handle.closed, isTrue);
    },
  );

  test(
    'Linux panel health alone does not admit hiding an unregistered icon',
    () async {
      final host = _Host()..registered = false;
      final provider = _Provider();
      final tray = NativeDesktopTray(
        provider: provider,
        linuxHost: host,
        linux: true,
        registrationTimeout: Duration.zero,
        retryDelay: Duration.zero,
      );
      await expectLater(tray.initialize(), throwsStateError);
      expect(tray.available, isFalse);
      expect(provider.handles.single.closed, isTrue);
      host.registered = true;
      await tray.initialize();
      expect(host.checks, contains('item-1'));
      expect(tray.available, isTrue);
      await tray.close();
    },
  );

  test('rapid Linux host loss and recovery rebuilds callback identity after in-flight work', () async {
    final host = _Host();
    final provider = _Provider();
    final tray = NativeDesktopTray(
      provider: provider,
      linuxHost: host,
      linux: true,
    );
    final actions = <DesktopTrayAction>[];
    tray.actions.listen(actions.add);
    await tray.initialize();
    final old = provider.handles.single..updateGate = Completer<void>();
    final updating = tray.update(_playing);
    await _turn();
    host.setAvailable(false);
    expect(tray.available, isFalse);
    old.callback(DesktopTrayAction.next);
    host.setAvailable(true);
    old.updateGate!.complete();
    await updating;
    await tray.initialize();
    expect(old.closed, isTrue);
    expect(provider.handles, hasLength(2));
    old.callback(DesktopTrayAction.show);
    provider.handles.last.callback(DesktopTrayAction.next);
    expect(actions, [DesktopTrayAction.next]);
    await tray.close();
  });

  test('health publication permits synchronous observer shutdown without reentry errors', () async {
    final provider = _Provider();
    final tray = NativeDesktopTray(provider: provider, linux: false);
    Future<void>? closing;
    tray.availability.listen((value) {
      if (value) closing = tray.close();
    });
    await tray.initialize();
    await _turn();
    await closing;
    expect(tray.available, isFalse);
    expect(provider.handles.single.closed, isTrue);
  });
}
