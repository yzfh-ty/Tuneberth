import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/core/backup/backup_archive.dart';
import 'package:tuneberth/core/platform/desktop_tray.dart';
import 'package:tuneberth/core/storage/app_preferences_snapshot.dart';
import 'package:tuneberth/core/storage/music_database_snapshot.dart';

import 'support/desktop_shell_fixture.dart';

Uint8List portableArchive(AppPreferencesSnapshot preferences) =>
    const BackupArchiveCodec().encode(
      BackupArchive(
        sourceLibraryId: '0123456789abcdef0123456789abcdef',
        createdAtMillis: 1700000000000,
        database: MusicDatabaseBackupSnapshot(
          catalogRevision: 0,
          localRevision: 0,
          tracks: const [],
          favorites: const [],
          playlists: const [],
          playlistItems: const [],
          history: const [],
          localRoots: const [],
          reservedIdentityIds: const {},
        ),
        preferences: preferences,
      ),
    );

Future<void> expectEndpointWithdrawn(DesktopShellFixture f) async {
  for (var i = 0; i < 100 && await f.endpoint.exists(); i++) {
    await Future<void>.delayed(const Duration(milliseconds: 1));
  }
  expect(await f.endpoint.exists(), isFalse);
  expect(f.runtime.isReady, isFalse);
  await expectLater(f.runtime.openExternalFiles(const []), throwsStateError);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<DesktopShellFixture> fixture({
    bool startRuntime = true,
    bool initializeTray = true,
    bool restoreable = false,
  }) async {
    final value = await DesktopShellFixture.create(
      startRuntime: startRuntime,
      initializeTray: initializeTray,
      restoreable: restoreable,
    );
    addTearDown(value.close);
    return value;
  }

  test(
    'default native close drains audio, media and the actual instance endpoint',
    () async {
      final f = await fixture();
      await f.play();
      expect(f.shell.closeToTray, isFalse);
      expect(await f.endpoint.exists(), isTrue);
      expect(await f.bridge.fromNative(), 'exit');
      expect(f.bridge.destroyed, isTrue);
      expect(f.engine.disposals, 1);
      expect(f.media.disposals, 1);
      expect(f.tray.closes, 1);
      expect(await f.endpoint.exists(), isFalse);
    },
  );

  test('confirmed close-to-tray survives repeated native closes and restores without releasing audio', () async {
    final f = await fixture();
    await f.play();
    final playback = f.runtime.current.playbackCoordinator;
    await f.shell.setCloseToTray(true);
    for (var i = 0; i < 3; i++) {
      expect(await f.bridge.fromNative(), 'hide');
      expect(f.shell.hidden, isTrue);
      expect(f.bridge.visible, isFalse);
      expect(f.runtime.isReady, isTrue);
      expect(f.runtime.current.playbackCoordinator, same(playback));
      expect(playback.isPlaying, isTrue);
      expect(f.engine.disposals, 0);
      expect(f.media.disposals, 0);
      expect(f.tray.closes, 0);
      expect(await f.endpoint.exists(), isTrue);
      await f.shell.showWindow();
      expect(f.shell.hidden, isFalse);
      expect(f.bridge.visible, isTrue);
    }
    expect(f.bridge.calls.where((call) => call == 'hide'), hasLength(3));
  });

  test('a native close waits for the durable setting ACK rather than its optimistic cache', () async {
    final f = await fixture();
    final gate = Completer<void>();
    addTearDown(() {
      if (!gate.isCompleted) gate.complete();
    });
    f.store.onWrite = (key, value) async {
      if (key.endsWith('desktop.close_to_tray')) await gate.future;
      return null;
    };
    final setting = f.shell.setCloseToTray(true);
    var decided = false;
    final closing = f.bridge.fromNative().then((value) {
      decided = true;
      return value;
    });
    await settleShell();
    expect(f.shell.saving, isTrue);
    expect(f.shell.closeToTray, isFalse);
    expect(decided, isFalse);
    expect(f.bridge.calls.where((call) => call == 'hide'), isEmpty);
    expect(f.engine.disposals, 0);
    gate.complete();
    await setting;
    expect(await closing, 'hide');
    expect(f.preferences.closeToTray, isTrue);
    expect(await f.endpoint.exists(), isTrue);
  });

  test(
    'failed setting leaves the durable policy and permits an explicit retry',
    () async {
      final f = await fixture();
      f.store.onWrite = (key, value) async =>
          key.endsWith('desktop.close_to_tray') ? false : null;
      await expectLater(f.shell.setCloseToTray(true), throwsStateError);
      expect(f.preferences.closeToTray, isFalse);
      expect(f.shell.closeToTray, isFalse);
      expect(f.shell.saving, isFalse);
      expect(f.engine.disposals, 0);
      f.store.onWrite = null;
      await f.shell.setCloseToTray(true);
      expect(await f.bridge.fromNative(), 'hide');
    },
  );

  test(
    'tray disappearance shows a hidden player and the next native close exits',
    () async {
      final f = await fixture();
      await f.play();
      await f.shell.setCloseToTray(true);
      await f.bridge.fromNative();
      f.tray.setAvailable(false);
      await settleShell();
      expect(f.bridge.visible, isTrue);
      expect(f.shell.hidden, isFalse);
      expect(f.shell.available, isFalse);
      expect(f.engine.disposals, 0);
      expect(f.graph.playbackCoordinator.isPlaying, isTrue);
      expect(await f.bridge.fromNative(), 'exit');
      expect(await f.endpoint.exists(), isFalse);
    },
  );

  test('losing the host while hide ACK is pending cannot strand an invisible player', () async {
    final f = await fixture();
    await f.play();
    await f.shell.setCloseToTray(true);
    f.bridge.hideGate = Completer<void>();
    final closing = f.bridge.fromNative();
    await settleShell();
    expect(f.bridge.visible, isFalse);
    f.tray.setAvailable(false);
    await settleShell();
    f.bridge.hideGate!.complete();
    expect(await closing, 'hide');
    await settleShell();
    expect(f.bridge.visible, isTrue);
    expect(f.shell.hidden, isFalse);
    expect(f.shell.available, isFalse);
    expect(f.engine.disposals, 0);
  });

  test('menu failure restores a hidden window and explicit retry rebuilds its current menu', () async {
    final f = await fixture();
    await f.play();
    await f.shell.setCloseToTray(true);
    await f.bridge.fromNative();
    f.tray.menuFailures = 1;
    await f.graph.playbackCoordinator.pause();
    await settleShell();
    expect(f.shell.available, isFalse);
    expect(f.bridge.visible, isTrue);
    expect(f.shell.hidden, isFalse);
    expect(f.engine.disposals, 0);
    await f.shell.retryTray();
    expect(f.shell.available, isTrue);
    expect(f.tray.menus.last.isPlaying, isFalse);
    expect(f.tray.menus.last.title, shellFirstTrack.title);
  });

  test(
    'initialization failure has a retry path without touching player resources',
    () async {
      final f = await fixture(initializeTray: false);
      f.tray.initializationFailures = 1;
      await f.shell.initialize();
      expect(f.shell.initializing, isFalse);
      expect(f.shell.available, isFalse);
      expect(f.shell.notice, isNotNull);
      expect(f.engine.disposals, 0);
      await f.shell.retryTray();
      expect(f.shell.available, isTrue);
      expect(f.tray.initializations, 2);
    },
  );

  test('explicit tray exit bypasses a saved hide policy and drains one owner for concurrent closes', () async {
    final f = await fixture();
    await f.play();
    await f.shell.setCloseToTray(true);
    await f.bridge.fromNative();
    f.engine.disposeGate = Completer<void>();
    final first = f.shell.requestExit();
    final second = f.shell.requestExit();
    final native = f.bridge.fromNative();
    await f.engine.disposeEntered.future;
    expect(f.shell.exiting, isTrue);
    expect(f.engine.disposals, 1);
    expect(f.media.disposals, 0);
    expect(f.bridge.destroyed, isFalse);
    f.engine.disposeGate!.complete();
    await Future.wait([first, second]);
    expect(await native, 'exit');
    await f.bridge.drainPostedRequests();
    expect(f.engine.disposals, 1);
    expect(f.media.disposals, 1);
    expect(f.tray.closes, 1);
    expect(await f.endpoint.exists(), isFalse);
  });

  test('exit awaits an already accepted tray initialization before its final close', () async {
    final f = await fixture(initializeTray: false);
    f.tray.initializeGate = Completer<void>();
    final initializing = f.shell.initialize();
    final closing = f.shell.requestExit();
    await settleShell();
    expect(f.tray.closes, 0);
    await expectEndpointWithdrawn(f);
    expect(f.bridge.calls.where((call) => call == 'requestClose'), isEmpty);
    expect(f.shell.exiting, isTrue);
    f.tray.initializeGate!.complete();
    await initializing;
    await closing;
    await f.bridge.drainPostedRequests();
    expect(f.tray.closes, 1);
    expect(f.engine.disposals, 1);
    expect(f.shell.available, isFalse);
  });

  test('exit waits for a setting already accepted and exits after its successful ACK', () async {
    final f = await fixture();
    final gate = Completer<void>();
    addTearDown(() {
      if (!gate.isCompleted) gate.complete();
    });
    f.store.onWrite = (key, value) async {
      if (key.endsWith('desktop.close_to_tray')) await gate.future;
      return null;
    };
    final setting = f.shell.setCloseToTray(true);
    final closing = f.shell.requestExit();
    await settleShell();
    await expectEndpointWithdrawn(f);
    expect(f.bridge.calls.where((call) => call == 'requestClose'), isEmpty);
    expect(f.tray.closes, 0);
    gate.complete();
    await setting;
    await closing;
    await f.bridge.drainPostedRequests();
    expect(f.preferences.closeToTray, isTrue);
    expect(f.bridge.decisions.last, 'exit');
    expect(f.engine.disposals, 1);
  });

  test('unconfirmed audio retirement restores the window and retries exact disposal', () async {
    final f = await fixture();
    await f.play();
    await f.shell.setCloseToTray(true);
    await f.bridge.fromNative();
    f.engine.disposalFailures = 1;
    await expectLater(f.shell.requestExit(), throwsStateError);
    expect(f.bridge.visible, isTrue);
    expect(f.bridge.destroyed, isFalse);
    expect(f.shell.exiting, isFalse);
    expect(f.media.disposals, 0);
    expect(f.engine.disposals, 1);
    expect(f.shell.available, isTrue);
    await settleShell();
    expect(f.tray.menus.last.exiting, isFalse);
    expect(f.tray.menus.last.allows(DesktopTrayAction.exit), isTrue);
    // A native retry must finish the retired graph despite a healthy tray
    // and the still-enabled durable hide policy.
    expect(await f.bridge.fromNative(), 'exit');
    expect(f.engine.disposals, 2);
    expect(f.media.disposals, 1);
    expect(f.bridge.destroyed, isTrue);
  });

  test(
    'IPC is withdrawn while native tray release remains unconfirmed',
    () async {
      final f = await fixture();
      f.tray.closeGate = Completer<void>();
      var finished = false;
      final closing = f.shell.requestExit().then((_) => finished = true);
      await settleShell();
      await expectEndpointWithdrawn(f);
      expect(finished, isFalse);
      expect(f.bridge.destroyed, isFalse);
      expect(f.bridge.calls.where((call) => call == 'requestClose'), isEmpty);
      f.tray.closeGate!.complete();
      await closing;
      await f.bridge.drainPostedRequests();
      expect(f.engine.disposals, 1);
      expect(f.media.disposals, 1);
      expect(f.bridge.destroyed, isTrue);
    },
  );

  test('native exit waits for an accepted first-menu acknowledgement after revoking IPC', () async {
    final f = await fixture(initializeTray: false);
    f.tray.updateGate = Completer<void>();
    final initializing = f.shell.initialize();
    await settleShell();
    expect(f.tray.menus, isNotEmpty);
    final closing = f.shell.requestExit();
    await expectEndpointWithdrawn(f);
    expect(f.bridge.calls.where((call) => call == 'requestClose'), isEmpty);
    expect(f.tray.closes, 0);
    f.tray.updateGate!.complete();
    await initializing;
    await closing;
    await f.bridge.drainPostedRequests();
    expect(f.tray.closes, 1);
    expect(f.bridge.destroyed, isTrue);
  });

  test('exit withdraws IPC while an accepted graph factory still owns native resources', () async {
    final gate = Completer<void>();
    final f = await DesktopShellFixture.create(
      startRuntime: false,
      initializeTray: false,
      graphGate: gate.future,
    );
    addTearDown(f.close);
    addTearDown(() {
      if (!gate.isCompleted) gate.complete();
    });
    final starting = f.runtime.start();
    final rejected = expectLater(starting, throwsStateError);
    await settleShell();
    final closing = f.shell.requestExit();
    await expectEndpointWithdrawn(f);
    expect(f.bridge.calls.where((call) => call == 'requestClose'), isEmpty);
    gate.complete();
    await rejected;
    await closing;
    await f.bridge.drainPostedRequests();
    expect(f.engine.disposals, 1);
    expect(f.media.disposals, 1);
    expect(f.bridge.destroyed, isTrue);
  });

  test(
    'menus follow meaningful playback state and do not rebuild on progress',
    () async {
      final f = await fixture();
      await f.play();
      await settleShell();
      expect(f.tray.menus.last.title, shellFirstTrack.title);
      expect(f.tray.menus.last.isPlaying, isTrue);
      expect(f.tray.menus.last.canGoNext, isTrue);
      final published = f.tray.menus.length;
      for (var seconds = 1; seconds <= 12; seconds++) {
        await f.engine.seek(Duration(seconds: seconds));
        await settleShell();
      }
      expect(f.tray.menus.length, published);
      await f.graph.playbackCoordinator.pause();
      await settleShell();
      expect(f.tray.menus.last.isPlaying, isFalse);
      expect(f.tray.menus.length, published + 1);
      f.tray.actionEvents.add(DesktopTrayAction.next);
      await settleShell();
      expect(f.graph.playbackCoordinator.currentTrack!.id, shellSecondTrack.id);
      expect(f.tray.menus.last.title, shellSecondTrack.title);
    },
  );

  test('machine-specific hide preference never enters archives or changes during portable restore', () async {
    final f = await fixture();
    final before = await f.preferences.exportSnapshot();
    final bytes = portableArchive(before);
    await f.shell.setCloseToTray(true);
    expect(
      portableArchive(await f.preferences.exportSnapshot()),
      orderedEquals(bytes),
    );
    await f.preferences.applySnapshot(before);
    expect(f.preferences.closeToTray, isTrue);
    await f.shell.setCloseToTray(false);
    final archive = const BackupArchiveCodec().decode(bytes);
    await f.preferences.applySnapshot(archive.preferences);
    expect(f.preferences.closeToTray, isFalse);
  });

  test('tray commands are fenced while restoring and bind only to the replacement graph', () async {
    final f = await fixture(restoreable: true);
    final backup = portableArchive(await f.preferences.exportSnapshot());
    await f.play();
    final first = f.graph.playbackCoordinator;
    await f.runtime.prepareRestore(backup);
    await settleShell();
    expect(f.runtime.isReady, isFalse);
    expect(f.tray.menus.last.canTogglePlayback, isFalse);
    final plays = f.engine.plays;
    f.tray.actionEvents.add(DesktopTrayAction.togglePlayback);
    f.tray.actionEvents.add(DesktopTrayAction.next);
    await settleShell();
    expect(f.engine.plays, plays);
    expect(f.engine.disposals, 1);
    await f.runtime.cancelRestore();
    expect(f.runtime.generation, 2);
    final current = f.runtime.current.playbackCoordinator;
    expect(identical(current, first), isFalse);
    await current.playQueue(f.tracks);
    await current.pause();
    f.tray.actionEvents.add(DesktopTrayAction.togglePlayback);
    await settleShell();
    expect(current.isPlaying, isTrue);
    expect(f.replacementEngines.single.plays, greaterThan(0));
    expect(f.engine.plays, plays);
    expect(f.tray.menus.last.title, shellFirstTrack.title);
  });
}
