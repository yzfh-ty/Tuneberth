import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tuneberth/app/app.dart';
import 'package:tuneberth/app/app_dependencies.dart';
import 'package:tuneberth/app/app_graph_environment.dart';
import 'package:tuneberth/app/app_process_services.dart';
import 'package:tuneberth/app/app_runtime_host.dart';
import 'package:tuneberth/app/app_theme.dart';
import 'package:tuneberth/core/backup/backup_archive.dart';
import 'package:tuneberth/core/storage/app_preferences.dart';
import 'package:tuneberth/core/storage/music_database.dart';
import 'package:tuneberth/core/storage/music_database_snapshot.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/playback/domain/playback_engine.dart';
import 'package:tuneberth/features/playback/domain/system_media_session.dart';
import 'package:tuneberth/features/settings/presentation/device_storage_transition_page.dart';

class _Media implements SystemMediaSession {
  final enteredClose = Completer<void>();
  Completer<void>? closeGate;
  int failures = 0;
  int closes = 0;
  @override
  void bindControls(SystemMediaControls controls) {}
  @override
  Future<void> updateMetadata(MusicTrack? track) async {}
  @override
  Future<void> updateQueueMetadata(List<MusicTrack> tracks, int index) async {}
  @override
  Future<void> updatePlaybackState(
    PlaybackState state, {
    bool canGoNext = false,
    bool canGoPrevious = false,
  }) async {}
  @override
  Future<void> dispose() async {
    closes++;
    if (!enteredClose.isCompleted) enteredClose.complete();
    await closeGate?.future;
    if (failures > 0) {
      failures--;
      throw StateError('Native media close not acknowledged');
    }
  }
}

class _Fixture {
  _Fixture({this.failRestore = false});
  final bool failRestore;
  final media = _Media();
  late Directory directory;
  late AppRuntimeHost runtime;

  Future<void> initialize() async {
    SharedPreferences.setMockInitialValues({});
    final preferences = await AppPreferences.load();
    directory = await Directory.systemTemp.createTemp('device-storage-exit-');
    final databasePath = p.join(directory.path, 'library.db');
    final process = AppProcessServices(createMediaSession: () async => media);
    runtime = AppRuntimeHost(
      process: process,
      createGraph: (services) async => AppDependencies.createInMemory(
        database: await MusicDatabase.open(customPath: databasePath),
        preferences: preferences,
        mediaSession: await services.acquireMediaSession(),
      ),
      environment: AppGraphEnvironment(
        loadPreferences: () async => preferences,
        openDatabase: () => failRestore
            ? throw StateError('Restore database unavailable')
            : MusicDatabase.open(customPath: databasePath),
        supportDirectory: () async => directory,
      ),
    );
    await runtime.start();
    if (failRestore) {
      final archive = BackupArchive(
        sourceLibraryId: '0123456789abcdef0123456789abcdef',
        createdAtMillis: 1,
        database: MusicDatabaseBackupSnapshot(
          catalogRevision: 1,
          localRevision: 0,
          tracks: [],
          favorites: [],
          playlists: [],
          playlistItems: [],
          history: [],
          localRoots: null,
          reservedIdentityIds: {},
        ),
        preferences: await preferences.exportSnapshot(),
      );
      await expectLater(
        runtime.prepareRestore(const BackupArchiveCodec().encode(archive)),
        throwsStateError,
      );
    } else {
      await expectLater(
        runtime.applyDeviceStorage(
          (_) async => throw StateError('Provider unavailable'),
        ),
        throwsStateError,
      );
    }
  }

  Future<void> close() async {
    media.failures = 0;
    if (media.closeGate != null && !media.closeGate!.isCompleted) {
      media.closeGate!.complete();
    }
    await runtime.close();
    await directory.delete(recursive: true);
  }
}

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();

  Future<_Fixture> fixture(
    WidgetTester tester, {
    bool failRestore = false,
  }) async {
    final result = (await tester.runAsync(() async {
      final value = _Fixture(failRestore: failRestore);
      await value.initialize();
      return value;
    }))!;
    addTearDown(() => tester.runAsync(result.close));
    return result;
  }

  Future<void> pumpUntil(WidgetTester tester, bool Function() done) async {
    for (var i = 0; i < 100 && !done(); i++) {
      await tester.pump();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 1)),
      );
    }
    expect(done(), isTrue);
    await tester.pump();
  }

  testWidgets(
    'failed migration exit waits for actual process close and ignores repeated taps',
    (tester) async {
      final f = await fixture(tester);
      f.media.closeGate = Completer<void>();
      var nativeExits = 0;
      binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'SystemNavigator.pop') nativeExits++;
          return null;
        },
      );
      addTearDown(
        () => binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );
      await tester.pumpWidget(TuneberthApp(runtime: f.runtime));
      await tester.pumpAndSettle();
      final exit = find.byKey(const ValueKey('exit-device-storage'));
      expect(exit, findsOneWidget);
      await tester.runAsync(() => tester.tap(exit));
      await pumpUntil(tester, () => f.media.closes == 1);
      expect(nativeExits, 0);
      expect(tester.widget<OutlinedButton>(exit).onPressed, isNull);
      await tester.runAsync(() => tester.tap(exit));
      expect(f.media.closes, 1);
      f.media.closeGate!.complete();
      await pumpUntil(tester, () => nativeExits == 1);
      expect(f.runtime.phase, AppRuntimePhase.closed);
      expect(f.media.closes, 1);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'unconfirmed close leaves a visible retry and does not pop the Activity',
    (tester) async {
      final f = await fixture(tester);
      f.media.failures = 1;
      var nativeExits = 0;
      binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'SystemNavigator.pop') nativeExits++;
          return null;
        },
      );
      addTearDown(
        () => binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );
      await tester.pumpWidget(TuneberthApp(runtime: f.runtime));
      await tester.pumpAndSettle();
      final exit = find.byKey(const ValueKey('exit-device-storage'));
      await tester.runAsync(() => tester.tap(exit));
      await pumpUntil(
        tester,
        () => find
            .byKey(const ValueKey('exit-device-storage-error'))
            .evaluate()
            .isNotEmpty,
      );
      expect(nativeExits, 0);
      expect(find.text('重试退出'), findsOneWidget);
      await tester.runAsync(() => tester.tap(exit));
      await pumpUntil(tester, () => nativeExits == 1);
      expect(f.media.closes, 2);
      expect(f.runtime.closeFailure, isNull);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'failed backup recovery offers exit and waits for its real process owner',
    (tester) async {
      final f = await fixture(tester, failRestore: true);
      f.media.closeGate = Completer<void>();
      var nativeExits = 0;
      binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'SystemNavigator.pop') nativeExits++;
          return null;
        },
      );
      addTearDown(
        () => binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );
      await tester.pumpWidget(TuneberthApp(runtime: f.runtime));
      await tester.pumpAndSettle();
      final exit = find.byKey(const ValueKey('backup-restore-exit'));
      await tester.ensureVisible(exit);
      await tester.runAsync(() => tester.tap(exit));
      await pumpUntil(tester, () => f.media.closes == 1);
      expect(nativeExits, 0);
      expect(tester.widget<OutlinedButton>(exit).onPressed, isNull);
      f.media.closeGate!.complete();
      await pumpUntil(tester, () => nativeExits == 1);
      expect(f.runtime.phase, AppRuntimePhase.closed);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'backup close failure replaces busy feedback with an actionable exit retry',
    (tester) async {
      final f = await fixture(tester, failRestore: true);
      f.media.failures = 1;
      var nativeExits = 0;
      binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'SystemNavigator.pop') nativeExits++;
          return null;
        },
      );
      addTearDown(
        () => binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );
      await tester.pumpWidget(TuneberthApp(runtime: f.runtime));
      await tester.pumpAndSettle();
      final exit = find.byKey(const ValueKey('backup-restore-exit'));
      await tester.ensureVisible(exit);
      await tester.runAsync(() => tester.tap(exit));
      await pumpUntil(tester, () => f.runtime.closeFailure != null);
      expect(nativeExits, 0);
      expect(find.text('退出尚未完成'), findsOneWidget);
      expect(find.text('重试退出'), findsOneWidget);
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(find.byType(LinearProgressIndicator), findsNothing);
      await tester.ensureVisible(exit);
      await tester.runAsync(() => tester.tap(exit));
      await pumpUntil(tester, () => nativeExits == 1);
      expect(f.media.closes, 2);
      expect(f.runtime.closeFailure, isNull);
      expect(tester.takeException(), isNull);
    },
  );

  for (final size in [const Size(375, 667), const Size(667, 375)]) {
    testWidgets('exit recovery fits $size with large text and safe areas', (
      tester,
    ) async {
      final f = await fixture(tester);
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      for (final theme in [AppTheme.light, AppTheme.dark]) {
        await tester.pumpWidget(
          MaterialApp(
            theme: theme,
            home: MediaQuery(
              data: const MediaQueryData(
                textScaler: TextScaler.linear(2),
                disableAnimations: true,
                padding: EdgeInsets.only(top: 24, bottom: 34),
              ),
              child: DeviceStorageTransitionPage(
                runtime: f.runtime,
                onExit: () async {},
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final exit = find.byKey(const ValueKey('exit-device-storage'));
        await tester.ensureVisible(exit);
        await tester.pumpAndSettle();
        expect(tester.getSize(exit).height, greaterThanOrEqualTo(48));
        expect(
          tester.getRect(exit).bottom,
          lessThanOrEqualTo(size.height - 34),
        );
        expect(tester.takeException(), isNull);
      }
    });
  }
}
