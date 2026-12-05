import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
// Delay a real directory-plan preference write while inspecting both entries.
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:tuneberth/app/app_dependencies.dart';
import 'package:tuneberth/app/app_theme.dart';
import 'package:tuneberth/core/storage/app_preferences.dart';
import 'package:tuneberth/core/storage/music_database.dart';
import 'package:tuneberth/features/library/domain/local_folder_relocation.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/library/presentation/library_controller.dart';
import 'package:tuneberth/features/offline/data/offline_directory_coordinator.dart';
import 'package:tuneberth/features/offline/data/offline_download_manager.dart';
import 'package:tuneberth/features/offline/presentation/offline_directory_controller.dart';
import 'package:tuneberth/features/settings/presentation/settings_page.dart';

import 'playback_session_and_queue_test.dart' show SessionTestEngine;

final class _RelocationUiStore extends InMemorySharedPreferencesStore {
  _RelocationUiStore() : super.empty();

  Completer<void>? directorySaveGate;
  bool directorySaveStarted = false;

  @override
  Future<bool> setValue(String valueType, String key, Object value) async {
    if (key.endsWith('tuneberth.offline.directory')) {
      directorySaveStarted = true;
      await directorySaveGate?.future;
    }
    return super.setValue(valueType, key, value);
  }
}

/// Attaches an error handler immediately, including while a test is waiting for
/// a deliberately blocked intermediate phase. Unexpected I/O failures must end
/// that wait rather than escape the widget zone and strand its cleanup.
final class _ObservedOperation {
  _ObservedOperation(Future<void> operation) {
    unawaited(
      operation.then<void>(
        (_) => done = true,
        onError: (Object error, StackTrace trace) {
          _error = error;
          _trace = trace;
          done = true;
        },
      ),
    );
  }

  bool done = false;
  Object? _error;
  StackTrace? _trace;

  void rethrowIfFailed() {
    if (_error != null) Error.throwWithStackTrace(_error!, _trace!);
  }

  Future<void> finish(WidgetTester tester) async {
    await _until(tester, () => done);
    rethrowIfFailed();
  }
}

Future<void> _until(WidgetTester tester, bool Function() ready) async {
  for (var i = 0; i < 400 && !ready(); i++) {
    await tester.pump(const Duration(milliseconds: 16));
    if (!ready()) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 1)),
      );
    }
  }
  expect(
    ready(),
    isTrue,
    reason: 'Relocation did not reach the expected state',
  );
  await tester.pump();
}

Future<void> _drain(WidgetTester tester, Future<void> Function() action) async {
  var done = false;
  Object? failure;
  StackTrace? trace;
  unawaited(
    Future<void>.sync(action).then(
      (_) => done = true,
      onError: (Object error, StackTrace stack) {
        failure = error;
        trace = stack;
        done = true;
      },
    ),
  );
  await _until(tester, () => done);
  if (failure != null) Error.throwWithStackTrace(failure!, trace!);
}

void main() {
  late Directory directory;
  late Directory oldRoot;
  late Directory newRoot;
  late MusicDatabase database;
  late AppDependencies deps;
  late OfflineDirectoryController offlineDirectory;
  OfflineDownloadManager? offlineManager;
  OfflineDirectoryLease? offlineLease;
  late _RelocationUiStore store;
  late List<MusicTrack> tracks;
  late GlobalKey boundary;
  var fontsLoaded = false;
  var pickerCalls = 0;
  var relocationsInFlight = 0;
  LocalFolderRelocationOutcome? lastRelocationOutcome;
  String? selectedRoot;
  Completer<String?>? pickerGate;

  setUp(() async {
    offlineManager = null;
    offlineLease = null;
    SharedPreferences.setMockInitialValues({});
    store = _RelocationUiStore();
    SharedPreferencesStorePlatform.instance = store;
    final temporary = await Directory.systemTemp.createTemp(
      'tuneberth-relocation-ui-',
    );
    directory = Directory(await temporary.resolveSymbolicLinks());
    oldRoot = await Directory(p.join(directory.path, '旧位置')).create();
    newRoot = await Directory(p.join(directory.path, '整理后的音乐收藏')).create();
    final file = await File(p.join(oldRoot.path, '夜航与沿途风景.wav'))
        .writeAsBytes([0, 1, 2, 3]);
    await file.copy(p.join(newRoot.path, p.basename(file.path)));
    final preferences = await AppPreferences.load();
    await preferences.setLocalFolders([oldRoot.path]);
    database = await MusicDatabase.openInMemory();
    offlineDirectory = OfflineDirectoryController(
      preferences: preferences,
      coordinator: OfflineDirectoryCoordinator(
        supportDirectory: Directory(p.join(directory.path, 'support')),
        defaultDirectory: Directory(p.join(directory.path, 'offline_audio')),
      ),
      localLibraryRoots: () => deps.libraryController.localFolders,
      localLibraryMutationInProgress: () =>
          deps.libraryController.isRelocatingLocalFolder,
    );
    offlineManager = await offlineDirectory
        .openAtStartup<OfflineDownloadManager>(
          reconcileCatalog: (snapshot) async {
            expect(snapshot, isEmpty);
          },
          openManager: (activeDirectory, lease) async {
            offlineLease = lease;
            final manager = OfflineDownloadManager(
              directory: activeDirectory,
              directoryLease: lease,
              resolveSource: (_, _) => throw StateError('Unexpected network'),
              accountId: () => null,
              sessionEpoch: () => 1,
            );
            try {
              await manager.initialize();
              return manager;
            } catch (_) {
              await manager.close();
              rethrow;
            }
          },
        );
    expect(offlineDirectory.available, isTrue);
    expect(offlineLease!.isReleased, isFalse);
    deps = AppDependencies.createInMemory(
      database: database,
      preferences: preferences,
      playbackEngine: SessionTestEngine(),
      offlineDirectory: offlineDirectory,
      offlineDownloads: offlineManager,
    );
    await deps.libraryController.initialize();
    await deps.libraryController.syncLocal();
    tracks = await database.getTracksBySource(MusicSourceType.local);
    expect(tracks, hasLength(1));
    await deps.libraryController.setFavorites([tracks.single.id], true);
    final playlist = await deps.libraryController.createPlaylist('原有歌单');
    await deps.libraryController.addTracksToPlaylist(playlist!, [
      tracks.single.id,
    ]);
    await database.recordPlayback(
      tracks.single.id,
      positionMs: 42000,
      incrementPlayCount: true,
    );
    selectedRoot = newRoot.path;
    pickerGate = null;
    pickerCalls = 0;
    relocationsInFlight = 0;
    lastRelocationOutcome = null;
    // Startup legitimately persisted activePath/storeId. Tests below observe
    // only the subsequent plan save and must not mistake startup for that gate.
    store.directorySaveStarted = false;
    store.directorySaveGate = null;
  });

  tearDown(() async {
    final saveGate = store.directorySaveGate;
    if (saveGate != null && !saveGate.isCompleted) saveGate.complete();
    final selection = pickerGate;
    if (selection != null && !selection.isCompleted) selection.complete(null);
    await deps.dispose();
    expect(offlineLease!.isReleased, isTrue);
    await directory.delete(recursive: true);
  });

  Future<void> capture(WidgetTester tester, String name) async {
    final destination = Platform.environment['TUNEBERTH_CAPTURE_DIR'];
    if (destination == null) return;
    final render =
        boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    await tester.runAsync(() async {
      final image = await render.toImage(pixelRatio: 1);
      try {
        final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
        await Directory(destination).create(recursive: true);
        await File(p.join(destination, '$name.png'))
            .writeAsBytes(bytes!.buffer.asUint8List());
      } finally {
        image.dispose();
      }
    });
  }

  Future<void> show(
    WidgetTester tester, {
    double width = 390,
    bool light = false,
  }) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = Size(width, 844);
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      await _drain(tester, deps.dispose);
      tester.view.resetDevicePixelRatio();
      tester.view.resetPhysicalSize();
    });
    if (!fontsLoaded && Platform.environment['TUNEBERTH_CAPTURE_DIR'] != null) {
      await tester.runAsync(() async {
        await (FontLoader(
          'MaterialIcons',
        )..addFont(rootBundle.load('fonts/MaterialIcons-Regular.otf'))).load();
        final font = File('C:/Windows/Fonts/msyh.ttc');
        if (await font.exists()) {
          await (FontLoader('Microsoft YaHei')..addFont(
                Future.value(ByteData.sublistView(await font.readAsBytes())),
              ))
              .load();
          fontsLoaded = true;
        }
      });
    }
    boundary = GlobalKey();
    final base = light ? AppTheme.light : AppTheme.dark;
    await tester.pumpWidget(
      RepaintBoundary(
        key: boundary,
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: fontsLoaded
              ? base.copyWith(
                  textTheme: base.textTheme.apply(
                    fontFamily: 'Microsoft YaHei',
                  ),
                )
              : base,
          locale: const Locale('zh', 'CN'),
          supportedLocales: const [Locale('zh', 'CN')],
          localizationsDelegates: GlobalMaterialLocalizations.delegates,
          home: Scaffold(
            appBar: AppBar(title: const Text('听泊 · 设置')),
            body: SettingsPage(
              themeMode: light ? ThemeMode.light : ThemeMode.dark,
              onThemeModeChanged: (_) {},
              authSession: deps.authSession,
              open115Gateway: deps.open115Gateway,
              libraryController: deps.libraryController,
              playbackCoordinator: deps.playbackCoordinator,
              preferences: deps.preferences,
              offlineDownloads: deps.offlineDownloads,
              offlineDirectory: deps.offlineDirectory,
              onRelocateLocalFolder: (oldPath, newPath) async {
                relocationsInFlight++;
                lastRelocationOutcome = null;
                try {
                  final result = await deps.relocateLocalFolder(
                    oldPath,
                    newPath,
                  );
                  lastRelocationOutcome = result;
                  return result;
                } finally {
                  relocationsInFlight--;
                }
              },
              relocationFolderPicker: () async {
                pickerCalls++;
                return pickerGate == null
                    ? selectedRoot
                    : await pickerGate!.future;
              },
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> openConfirmation(WidgetTester tester) async {
    await tester.tap(
      find.byKey(ValueKey('relocate-local-folder-${oldRoot.path}')),
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('local-folder-relocation-confirmation')),
      findsOneWidget,
    );
  }

  Future<void> confirm(WidgetTester tester) async {
    await tester.tap(
      find.byKey(const ValueKey('confirm-local-folder-relocation')),
    );
    await tester.pump();
  }

  Future<void> preserved() async {
    expect(await database.getFavoriteIds(), {tracks.single.id});
    expect((await database.getPlaylists()).single.trackIds, [tracks.single.id]);
    final history = (await database.getRecentHistory()).single;
    expect(history.trackId, tracks.single.id);
    expect(history.playCount, 1);
    expect(history.lastPositionMs, 42000);
  }

  void expectReadableFolder(WidgetTester tester, String folder) {
    final name = find.byKey(ValueKey('local-folder-name-$folder'));
    expect(name, findsOneWidget);
    expect(tester.widget<Text>(name).data, p.basename(folder));
    final path = tester.widget<Text>(
      find.byKey(ValueKey('local-folder-path-$folder')),
    );
    expect(path.data, folder);
    expect(path.overflow, TextOverflow.ellipsis);
    expect(
      tester.renderObject<RenderParagraph>(name).didExceedMaxLines,
      isFalse,
      reason: 'The source name must remain readable in its allocated width',
    );
    expect(
      tester
          .widget<Tooltip>(
            find.byKey(ValueKey('local-folder-location-$folder')),
          )
          .message,
      folder,
    );
    expect(
      find.descendant(
        of: find.byKey(ValueKey('relocate-local-folder-$folder')),
        matching: find.widgetWithText(TextButton, '重新定位'),
      ),
      findsOneWidget,
    );
  }

  Future<void> waitForRelocationSuccess(WidgetTester tester) async {
    final relocatedButton = find.descendant(
      of: find.byKey(ValueKey('relocate-local-folder-${newRoot.path}')),
      matching: find.byType(TextButton),
    );
    // Roots are published before the preference mirror and projection reads
    // finish. Continue yielding real I/O until the application future and the
    // button callback have both reached their successful terminal state.
    await _until(tester, () {
      if (relocationsInFlight != 0 ||
          lastRelocationOutcome == null ||
          deps.libraryController.isRelocatingLocalFolder ||
          !deps.libraryController.localFolders.contains(newRoot.path) ||
          relocatedButton.evaluate().length != 1) {
        return false;
      }
      return tester.widget<TextButton>(relocatedButton).onPressed != null &&
          find.textContaining('已重新定位 1 首歌曲').evaluate().isNotEmpty;
    });
    expect(lastRelocationOutcome!.warning, isNull);
    expectReadableFolder(tester, newRoot.path);
    expect(deps.preferences!.localFolders, [newRoot.path]);
    await tester.runAsync(() async {
      final snapshot = await database.getLocalLibrarySnapshot();
      expect(snapshot.roots, [newRoot.path]);
      expect(snapshot.tracks.single.id, tracks.single.id);
      expect(
        snapshot.tracks.single.filePath,
        p.join(newRoot.path, tracks.single.fileName),
      );
    });
  }

  Future<void> whileDirectoryPlanIsSaving(
    WidgetTester tester,
    Future<void> Function() inspect,
  ) async {
    final gate = Completer<void>();
    store.directorySaveStarted = false;
    store.directorySaveGate = gate;
    final saving = _ObservedOperation(
      offlineDirectory.selectParentDirectory(newRoot.path),
    );
    try {
      await _until(tester, () => store.directorySaveStarted || saving.done);
      saving.rethrowIfFailed();
      expect(store.directorySaveStarted, isTrue);
      expect(saving.done, isFalse);
      await inspect();
    } finally {
      if (!gate.isCompleted) gate.complete();
      try {
        await saving.finish(tester);
      } finally {
        store.directorySaveGate = null;
      }
    }
  }

  testWidgets('picker and confirmation cancellation make no source changes', (
    tester,
  ) async {
    await show(tester);
    selectedRoot = null;
    await tester.tap(
      find.byKey(ValueKey('relocate-local-folder-${oldRoot.path}')),
    );
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(deps.libraryController.localFolders, [oldRoot.path]);
    selectedRoot = newRoot.path;
    await openConfirmation(tester);
    expect(find.textContaining('应用不会搬动或删除音频文件。'), findsOneWidget);
    await tester.tap(find.widgetWithText(TextButton, '取消'));
    await tester.pumpAndSettle();
    expect(pickerCalls, 2);
    expect(deps.libraryController.localFolders, [oldRoot.path]);
    expect((await tester.runAsync(database.getLocalLibrarySnapshot))!.roots, [
      oldRoot.path,
    ]);
    await tester.runAsync(preserved);
  });

  testWidgets(
    'confirmation commits the actual new location and refreshes its source row',
    (tester) async {
      await show(tester);
      await openConfirmation(tester);
      expect(find.textContaining('收藏、歌单、播放记录、歌词偏移和队列'), findsOneWidget);
      expect(deps.libraryController.localFolders, [oldRoot.path]);
      await confirm(tester);
      await waitForRelocationSuccess(tester);
      await tester.pumpAndSettle();
      expect(
        find.byKey(ValueKey('relocate-local-folder-${newRoot.path}')),
        findsOneWidget,
      );
      expect(find.textContaining('已重新定位 1 首歌曲'), findsOneWidget);
      expect(deps.preferences!.localFolders, [newRoot.path]);
      await tester.runAsync(preserved);
    },
  );

  testWidgets(
    'missing files show a safe failure and the same source can be retried',
    (tester) async {
      await show(tester);
      final target = File(p.join(newRoot.path, tracks.single.fileName));
      await tester.runAsync(target.delete);
      await openConfirmation(tester);
      await confirm(tester);
      await _until(
        tester,
        () =>
            !deps.libraryController.isRelocatingLocalFolder &&
            deps.libraryController.errorMessage != null,
      );
      await tester.pumpAndSettle();
      expect(deps.libraryController.localFolders, [oldRoot.path]);
      expect(
        find.byKey(ValueKey('relocate-local-folder-${oldRoot.path}')),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
      await tester.runAsync(
        () => File(tracks.single.filePath).copy(target.path),
      );
      await openConfirmation(tester);
      await confirm(tester);
      await waitForRelocationSuccess(tester);
      await tester.runAsync(preserved);
    },
  );

  testWidgets('native folder picker is single flight', (tester) async {
    await show(tester);
    pickerGate = Completer<String?>();
    final button = find.byKey(
      ValueKey('relocate-local-folder-${oldRoot.path}'),
    );
    await tester.tap(button);
    await tester.pump();
    await tester.tap(button);
    await tester.pump();
    expect(pickerCalls, 1);
    pickerGate!.complete(null);
    await tester.pumpAndSettle();
    expect(deps.libraryController.localFolders, [oldRoot.path]);
  });

  testWidgets(
    'saving an offline plan blocks the application relocation entry and its controls',
    (tester) async {
      await show(tester);
      await whileDirectoryPlanIsSaving(tester, () async {
        expect(offlineDirectory.busy, isTrue);
        expect(
          tester
              .widget<TextButton>(
                find.descendant(
                  of: find.byKey(
                    ValueKey('relocate-local-folder-${oldRoot.path}'),
                  ),
                  matching: find.byType(TextButton),
                ),
              )
              .onPressed,
          isNull,
        );
        expect(
          tester
              .widget<OutlinedButton>(
                find.byKey(const ValueKey('add-local-folder-button')),
              )
              .onPressed,
          isNull,
        );
        await _drain(tester, () async {
          await expectLater(
            deps.relocateLocalFolder(oldRoot.path, newRoot.path),
            throwsA(isA<LocalFolderRelocationException>()),
          );
          expect((await database.getLocalLibrarySnapshot()).roots, [
            oldRoot.path,
          ]);
          await preserved();
        });
        expect(deps.libraryController.isRelocatingLocalFolder, isFalse);
      });
      await tester.pumpAndSettle();
      expect(offlineDirectory.pendingPlan, isNotNull);
      // Even after the save lock clears, the durable pending destination must
      // stay excluded from a relocation into one of its parent directories.
      await _drain(tester, () async {
        await expectLater(
          deps.relocateLocalFolder(oldRoot.path, newRoot.path),
          throwsA(isA<LocalFolderRelocationException>()),
        );
        expect((await database.getLocalLibrarySnapshot()).roots, [
          oldRoot.path,
        ]);
        await preserved();
      });
      expect(deps.libraryController.localFolders, [oldRoot.path]);
    },
  );

  testWidgets(
    'an accepted relocation blocks offline changes and restores both controls after commit',
    (tester) async {
      await show(tester);
      final release = Completer<void>();
      var entered = false;
      LocalFolderRelocationOutcome? outcome;
      final relocation = _ObservedOperation(
        deps.libraryController
            .relocateLocalFolder(
              oldRoot.path,
              newRoot.path,
              runWithPlayback: (_, commit) async {
                entered = true;
                await release.future;
                await commit();
              },
            )
            .then<void>((value) => outcome = value),
      );
      try {
        // The controller reserves ownership before its first async stage, so an
        // already-open native picker cannot create a competing durable plan.
        await expectLater(
          offlineDirectory.selectParentDirectory(newRoot.path),
          throwsA(isA<OfflineDirectoryException>()),
        );
        await _until(tester, () => entered || relocation.done);
        relocation.rethrowIfFailed();
        expect(entered, isTrue);
        expect(
          tester
              .widget<OutlinedButton>(
                find.byKey(const ValueKey('offline-directory-choose')),
              )
              .onPressed,
          isNull,
        );
        expect(offlineDirectory.pendingPlan, isNull);
        expect(store.directorySaveStarted, isFalse);
      } finally {
        if (!release.isCompleted) release.complete();
        await relocation.finish(tester);
      }
      expect(outcome!.warning, isNull);
      await tester.runAsync(preserved);
      await tester.pumpAndSettle();
      expect(deps.libraryController.localFolders, [newRoot.path]);
      expect(
        tester
            .widget<OutlinedButton>(
              find.byKey(const ValueKey('offline-directory-choose')),
            )
            .onPressed,
        isNotNull,
      );
      await _drain(
        tester,
        () => offlineDirectory.selectParentDirectory(
          p.join(directory.path, 'separate-offline-location'),
        ),
      );
      expect(offlineDirectory.pendingPlan, isNotNull);
    },
  );

  testWidgets(
    'an old relocation picker result is ignored while an offline plan is saving',
    (tester) async {
      await show(tester);
      pickerGate = Completer<String?>();
      await tester.tap(
        find.byKey(ValueKey('relocate-local-folder-${oldRoot.path}')),
      );
      await tester.pump();
      await whileDirectoryPlanIsSaving(tester, () async {
        pickerGate!.complete(newRoot.path);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(find.byType(AlertDialog), findsNothing);
        expect(deps.libraryController.isRelocatingLocalFolder, isFalse);
        expect(deps.libraryController.localFolders, [oldRoot.path]);
      });
      await tester.runAsync(preserved);
    },
  );

  for (final presentation in [(390.0, false), (1280.0, true)]) {
    final width = presentation.$1;
    final light = presentation.$2;
    final name = '${width.toInt()}-${light ? 'light' : 'dark'}';
    testWidgets('relocation confirmation and source state fit $name', (
      tester,
    ) async {
      await show(tester, width: width, light: light);
      expectReadableFolder(tester, oldRoot.path);
      await capture(tester, 'local-relocation-sources-$name');
      await openConfirmation(tester);
      await capture(tester, 'local-relocation-confirm-$name');
      expect(tester.takeException(), isNull);
      final action = find.byKey(
        const ValueKey('confirm-local-folder-relocation'),
      );
      expect(tester.getRect(action).bottom, lessThanOrEqualTo(844));
      await confirm(tester);
      await waitForRelocationSuccess(tester);
      await tester.pumpAndSettle();
      await capture(tester, 'local-relocation-success-$name');
      expect(tester.takeException(), isNull);
      await tester.runAsync(preserved);
    });
  }
}
