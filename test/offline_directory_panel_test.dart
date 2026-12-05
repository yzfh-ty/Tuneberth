import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
// Inject platform write acknowledgements for the direct preferences dependency.
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:tuneberth/app/app_theme.dart';
import 'package:tuneberth/core/storage/app_preferences.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/offline/data/offline_directory_coordinator.dart';
import 'package:tuneberth/features/offline/data/offline_download_manager.dart';
import 'package:tuneberth/features/offline/presentation/offline_directory_controller.dart';
import 'package:tuneberth/features/offline/presentation/offline_directory_panel.dart';

const _directoryKey = 'tuneberth.offline.directory';
const _currentKey = ValueKey('offline-directory-current');
const _pendingKey = ValueKey('offline-directory-pending');
const _chooseKey = ValueKey('offline-directory-choose');
const _cancelKey = ValueKey('offline-directory-cancel');
const _errorKey = ValueKey('offline-directory-error');

final class _DirectoryStore extends InMemorySharedPreferencesStore {
  _DirectoryStore() : super.empty();

  bool rejectWrites = false;
  bool acknowledgeWithoutWriting = false;

  @override
  Future<bool> setValue(String valueType, String key, Object value) {
    if (key.endsWith(_directoryKey)) {
      if (rejectWrites) return Future.value(false);
      if (acknowledgeWithoutWriting) return Future.value(true);
    }
    return super.setValue(valueType, key, value);
  }
}

final class _DirectoryFixture {
  _DirectoryFixture({
    required this.sandbox,
    required this.preferences,
    required this.coordinator,
    required this.controller,
  });

  static Future<_DirectoryFixture> create({
    Future<void> Function(Directory, Directory, AppPreferences)? configure,
    bool Function()? localLibraryMutationInProgress,
  }) async {
    final temporary = await Directory.systemTemp.createTemp(
      'tuneberth-directory-panel-',
    );
    // Match the lease coordinator's real filesystem casing before deriving
    // any expected source/target paths or persisted test preferences.
    final sandbox = Directory(await temporary.resolveSymbolicLinks());
    final support = Directory(p.join(sandbox.path, 'support'));
    final defaultDirectory = Directory(p.join(support.path, 'offline_audio'));
    final preferences = await AppPreferences.load();
    await configure?.call(sandbox, defaultDirectory, preferences);
    final coordinator = OfflineDirectoryCoordinator(
      supportDirectory: support,
      defaultDirectory: defaultDirectory,
    );
    return _DirectoryFixture(
      sandbox: sandbox,
      preferences: preferences,
      coordinator: coordinator,
      controller: OfflineDirectoryController(
        preferences: preferences,
        coordinator: coordinator,
        localLibraryRoots: () => const [],
        localLibraryMutationInProgress: localLibraryMutationInProgress,
      ),
    );
  }

  final Directory sandbox;
  final AppPreferences preferences;
  final OfflineDirectoryCoordinator coordinator;
  final OfflineDirectoryController controller;
  final openedPaths = <String>[];
  final catalogSnapshots = <List<MusicTrack>>[];
  OfflineDownloadManager? manager;
  OfflineDirectoryLease? adoptedLease;
  Future<void>? _closing;

  String get selectedParent => p.join(sandbox.path, 'external-music');
  String get selectedTarget =>
      p.join(selectedParent, OfflineDirectoryCoordinator.managedDirectoryName);

  Future<void> open() async {
    await controller.openAtStartup<OfflineDownloadManager>(
      reconcileCatalog: (tracks) async {
        catalogSnapshots.add(List.unmodifiable(tracks));
      },
      openManager: (directory, lease) async {
        openedPaths.add(directory.path);
        adoptedLease = lease;
        final value = OfflineDownloadManager(
          directory: directory,
          directoryLease: lease,
          resolveSource: (_, _) =>
              throw StateError('unexpected network request'),
          accountId: () => null,
          sessionEpoch: () => 1,
        );
        manager = value;
        await value.initialize();
        return value;
      },
    );
  }

  Future<void> close() => _closing ??= _close();

  Future<void> _close() async {
    try {
      await manager?.close();
    } finally {
      await controller.close();
      if (await sandbox.exists()) await sandbox.delete(recursive: true);
    }
  }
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
  for (var attempt = 0; attempt < 500 && !done; attempt++) {
    await tester.pump(const Duration(milliseconds: 16));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 1)),
    );
  }
  expect(done, isTrue, reason: 'directory operation did not complete');
  if (failure != null) Error.throwWithStackTrace(failure!, trace!);
}

Future<_DirectoryFixture> _widgetFixture(
  WidgetTester tester, {
  bool open = true,
  Future<void> Function(Directory, Directory, AppPreferences)? configure,
}) async {
  late _DirectoryFixture fixture;
  await tester.runAsync(() async {
    fixture = await _DirectoryFixture.create(configure: configure);
  });
  addTearDown(() async {
    await tester.pumpWidget(const SizedBox.shrink());
    await _drain(tester, fixture.close);
  });
  if (open) await _drain(tester, fixture.open);
  return fixture;
}

Widget _host(
  _DirectoryFixture fixture, {
  Future<String?> Function()? picker,
  bool light = false,
  GlobalKey? boundary,
  bool capture = false,
  bool enabled = true,
}) {
  final theme = light ? AppTheme.light : AppTheme.dark;
  final app = MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: capture
        ? theme.copyWith(
            textTheme: theme.textTheme.apply(fontFamily: 'Microsoft YaHei'),
          )
        : theme,
    home: Scaffold(
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: Align(
          alignment: Alignment.topLeft,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 720),
            child: OfflineDirectoryPanel(
              controller: fixture.controller,
              pickParentDirectory: picker,
              enabled: enabled,
            ),
          ),
        ),
      ),
    ),
  );
  return boundary == null ? app : RepaintBoundary(key: boundary, child: app);
}

Future<void> _tapAndFinish(WidgetTester tester, Key key) async {
  await tester.ensureVisible(find.byKey(key));
  await tester.tap(find.byKey(key));
  await tester.pump();
  for (
    var attempt = 0;
    attempt < 500 &&
        find.byType(CircularProgressIndicator).evaluate().isNotEmpty;
    attempt++
  ) {
    await tester.pump(const Duration(milliseconds: 16));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 1)),
    );
  }
  expect(find.byType(CircularProgressIndicator), findsNothing);
  await tester.pumpAndSettle();
}

String _pathText(WidgetTester tester, Key key) =>
    tester.widget<SelectableText>(find.byKey(key)).data!;

Future<void> _loadCaptureFonts() async {
  await (FontLoader(
    'MaterialIcons',
  )..addFont(rootBundle.load('fonts/MaterialIcons-Regular.otf'))).load();
  final font = File('C:/Windows/Fonts/msyh.ttc');
  if (await font.exists()) {
    await (FontLoader('Microsoft YaHei')..addFont(
          Future.value(ByteData.sublistView(await font.readAsBytes())),
        ))
        .load();
  }
}

Future<void> _capture(
  WidgetTester tester,
  GlobalKey boundary,
  String output,
  String name,
) async {
  await tester.pumpAndSettle();
  final render =
      boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  await tester.runAsync(() async {
    final image = await render.toImage(pixelRatio: 1);
    try {
      final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
      await Directory(output).create(recursive: true);
      await File(p.join(output, name))
          .writeAsBytes(bytes!.buffer.asUint8List());
    } finally {
      image.dispose();
    }
  });
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test(
    'local relocation blocks every directory mutation before side effects',
    () async {
      var relocating = false;
      final fixture = await _DirectoryFixture.create(
        localLibraryMutationInProgress: () => relocating,
      );
      addTearDown(fixture.close);
      await fixture.open();
      final before = fixture.preferences.offlineDirectoryJson;
      relocating = true;
      for (final action in <Future<void> Function()>[
        () => fixture.controller.selectParentDirectory(fixture.selectedParent),
        fixture.controller.restoreDefaultDirectory,
        fixture.controller.cancelPending,
      ]) {
        await expectLater(
          action(),
          throwsA(
            isA<OfflineDirectoryException>().having(
              (error) => error.message,
              'message',
              contains('音乐文件夹正在重新定位'),
            ),
          ),
        );
        expect(fixture.controller.busy, isFalse);
        expect(fixture.controller.pendingPlan, isNull);
        expect(fixture.preferences.offlineDirectoryJson, before);
        expect(await Directory(fixture.selectedTarget).exists(), isFalse);
      }
      relocating = false;
      await fixture.controller.selectParentDirectory(fixture.selectedParent);
      expect(
        fixture.controller.pendingPlan!.targetPath,
        fixture.selectedTarget,
      );
    },
  );

  test(
    'close from the first busy notification waits for the registered mutation',
    () async {
      final fixture = await _DirectoryFixture.create();
      addTearDown(fixture.close);
      await fixture.open();
      Future<void>? closing;
      var closed = false;
      fixture.controller.addListener(() {
        if (fixture.controller.busy && closing == null) {
          closing = fixture.controller.close().then((_) => closed = true);
        }
      });
      final changing = fixture.controller.selectParentDirectory(
        fixture.selectedParent,
      );
      expect(closing, isNotNull);
      expect(closed, isFalse);
      await changing;
      await closing;
      expect(closed, isTrue);
      expect(
        fixture.controller.pendingPlan!.targetPath,
        fixture.selectedTarget,
      );
      final raw = await SharedPreferences.getInstance();
      await raw.reload();
      final saved = jsonDecode(
        AppPreferences.fromSharedPreferences(raw).offlineDirectoryJson!,
      ) as Map;
      expect((saved['pending'] as Map)['targetPath'], fixture.selectedTarget);
    },
  );

  testWidgets('disabled directory controls do not launch the picker', (
    tester,
  ) async {
    final fixture = await _widgetFixture(tester);
    var picks = 0;
    await tester.pumpWidget(
      _host(
        fixture,
        enabled: false,
        picker: () async {
          picks++;
          return fixture.selectedParent;
        },
      ),
    );
    final button = tester.widget<OutlinedButton>(find.byKey(_chooseKey));
    expect(button.onPressed, isNull);
    expect(picks, 0);
    expect(fixture.controller.pendingPlan, isNull);
  });

  testWidgets(
    'a picker result cannot save after directory controls become disabled',
    (tester) async {
      final fixture = await _widgetFixture(tester);
      final selection = Completer<String?>();
      final before = fixture.preferences.offlineDirectoryJson;
      Future<String?> pick() => selection.future;
      await tester.pumpWidget(_host(fixture, picker: pick));
      await tester.tap(find.byKey(_chooseKey));
      await tester.pump();
      await tester.pumpWidget(_host(fixture, picker: pick, enabled: false));
      selection.complete(fixture.selectedParent);
      await tester.pumpAndSettle();
      expect(fixture.controller.pendingPlan, isNull);
      expect(fixture.preferences.offlineDirectoryJson, before);
      expect(find.byKey(_errorKey), findsNothing);
      await tester.runAsync(() async {
        expect(await Directory(fixture.selectedTarget).exists(), isFalse);
      });
    },
  );

  test(
    'startup manager owns the real lease and persists the active store',
    () async {
      final fixture = await _DirectoryFixture.create();
      addTearDown(fixture.close);
      await fixture.open();
      final active = fixture.controller.activePath;
      expect(fixture.controller.available, isTrue);
      expect(fixture.adoptedLease!.isReleased, isFalse);
      expect(fixture.openedPaths, [active]);
      await expectLater(
        OfflineDirectoryLease.acquire(Directory(active)),
        throwsStateError,
      );
      final raw = await SharedPreferences.getInstance();
      await raw.reload();
      final saved = jsonDecode(
        AppPreferences.fromSharedPreferences(raw).offlineDirectoryJson!,
      ) as Map;
      expect(saved['activePath'], active);
      expect(saved['activeStoreId'], matches(RegExp(r'^[a-f0-9]{32}$')));
      expect(saved['pending'], isNull);
      expect(await File(p.join(active, 'manifest.json')).exists(), isTrue);
      await fixture.manager!.close();
      expect(fixture.adoptedLease!.isReleased, isTrue);
      final nextOwner = await OfflineDirectoryLease.acquire(Directory(active));
      await nextOwner.release();
    },
  );

  testWidgets(
    'cancelled migration preserves the active manager and source files',
    (tester) async {
      final fixture = await _widgetFixture(tester);
      final active = fixture.controller.activePath;
      late String manifest;
      await tester.runAsync(() async {
        manifest = await File(p.join(active, 'manifest.json')).readAsString();
      });
      await tester.pumpWidget(
        _host(fixture, picker: () async => fixture.selectedParent),
      );
      await _tapAndFinish(tester, _chooseKey);
      expect(find.byKey(_pendingKey), findsOneWidget);
      expect(_pathText(tester, _currentKey), active);
      await _tapAndFinish(tester, _cancelKey);
      expect(fixture.controller.pendingPlan, isNull);
      expect(fixture.controller.activePath, active);
      expect(find.byKey(_pendingKey), findsNothing);
      expect(find.byKey(_chooseKey), findsOneWidget);
      expect(find.byKey(_errorKey), findsNothing);
      expect(fixture.openedPaths, [active]);
      expect(fixture.adoptedLease!.isReleased, isFalse);
      await tester.runAsync(() async {
        final raw = await SharedPreferences.getInstance();
        await raw.reload();
        final saved = jsonDecode(
          AppPreferences.fromSharedPreferences(raw).offlineDirectoryJson!,
        ) as Map;
        expect(saved['pending'], isNull);
        expect(saved['activePath'], active);
        expect(
          await File(p.join(active, 'manifest.json')).readAsString(),
          manifest,
        );
      });
    },
  );

  testWidgets(
    'closing the picker leaves persisted and active settings unchanged',
    (tester) async {
      final fixture = await _widgetFixture(tester);
      final before = fixture.preferences.offlineDirectoryJson;
      var pickerCalls = 0;
      await tester.pumpWidget(
        _host(
          fixture,
          picker: () async {
            pickerCalls++;
            return null;
          },
        ),
      );
      await _tapAndFinish(tester, _chooseKey);
      expect(pickerCalls, 1);
      expect(fixture.preferences.offlineDirectoryJson, before);
      expect(fixture.controller.pendingPlan, isNull);
      expect(find.byKey(_pendingKey), findsNothing);
      expect(find.byKey(_errorKey), findsNothing);
      expect(fixture.openedPaths, [fixture.controller.activePath]);
      await tester.runAsync(() async {
        expect(await Directory(fixture.selectedTarget).exists(), isFalse);
      });
    },
  );

  testWidgets(
    'rejected preference writes never display a saved migration plan',
    (tester) async {
      final store = _DirectoryStore();
      SharedPreferencesStorePlatform.instance = store;
      final fixture = await _widgetFixture(tester);
      final before = fixture.preferences.offlineDirectoryJson;
      final active = fixture.controller.activePath;
      store.rejectWrites = true;
      await tester.pumpWidget(
        _host(fixture, picker: () async => fixture.selectedParent),
      );
      await _tapAndFinish(tester, _chooseKey);
      expect(find.byKey(_errorKey), findsOneWidget);
      expect(find.textContaining('目录计划未能保存'), findsOneWidget);
      expect(find.byKey(_pendingKey), findsNothing);
      expect(find.text('重启后迁移到'), findsNothing);
      expect(fixture.controller.pendingPlan, isNull);
      expect(fixture.controller.activePath, active);
      expect(fixture.controller.busy, isFalse);
      expect(_pathText(tester, _currentKey), active);
      await tester.runAsync(() async {
        final raw = await SharedPreferences.getInstance();
        await raw.reload();
        expect(
          AppPreferences.fromSharedPreferences(raw).offlineDirectoryJson,
          before,
        );
      });
      store.rejectWrites = false;
      await _tapAndFinish(tester, _chooseKey);
      expect(find.byKey(_errorKey), findsNothing);
      expect(
        fixture.controller.pendingPlan!.targetPath,
        fixture.selectedTarget,
      );
    },
  );

  test(
    'a successful write acknowledgement still requires durable readback',
    () async {
      final store = _DirectoryStore();
      SharedPreferencesStorePlatform.instance = store;
      final fixture = await _DirectoryFixture.create();
      addTearDown(fixture.close);
      await fixture.open();
      final before = fixture.preferences.offlineDirectoryJson;
      store.acknowledgeWithoutWriting = true;
      await expectLater(
        fixture.controller.selectParentDirectory(fixture.selectedParent),
        throwsStateError,
      );
      expect(fixture.controller.pendingPlan, isNull);
      expect(fixture.controller.busy, isFalse);
      expect(fixture.preferences.offlineDirectoryJson, before);
      final raw = await SharedPreferences.getInstance();
      await raw.reload();
      expect(
        AppPreferences.fromSharedPreferences(raw).offlineDirectoryJson,
        before,
      );
    },
  );

  testWidgets(
    'an unavailable saved path warns without opening an empty default',
    (tester) async {
      late String missing;
      final fixture = await _widgetFixture(
        tester,
        open: false,
        configure: (sandbox, _, preferences) async {
          missing = p.join(sandbox.path, 'disconnected-drive', 'offline');
          await preferences.setOfflineDirectoryJson(
            jsonEncode({
              'version': 1,
              'activePath': missing,
              'activeStoreId': 'a' * 32,
              'pending': null,
              'retainedRoots': <String>[],
            }),
          );
        },
      );
      final before = fixture.preferences.offlineDirectoryJson;
      await _drain(tester, () async {
        await expectLater(
          fixture.open(),
          throwsA(isA<OfflineDirectoryException>()),
        );
      });
      await tester.pumpWidget(_host(fixture));
      expect(fixture.controller.available, isFalse);
      expect(fixture.controller.activePath, missing);
      expect(_pathText(tester, _currentKey), missing);
      expect(find.byKey(_errorKey), findsOneWidget);
      expect(find.textContaining('原曲库与关联已保留'), findsOneWidget);
      expect(fixture.openedPaths, isEmpty);
      expect(fixture.catalogSnapshots, isEmpty);
      expect(fixture.preferences.offlineDirectoryJson, before);
      await tester.runAsync(() async {
        expect(await Directory(missing).exists(), isFalse);
        expect(await fixture.coordinator.defaultDirectory.exists(), isFalse);
      });
    },
  );

  testWidgets(
    'corrupt persisted configuration disables changes and preserves it',
    (tester) async {
      SharedPreferences.setMockInitialValues({_directoryKey: false});
      final fixture = await _widgetFixture(tester, open: false);
      await tester.pumpWidget(_host(fixture));
      expect(fixture.controller.configurationValid, isFalse);
      expect(find.textContaining('离线目录设置损坏'), findsOneWidget);
      expect(
        tester.widget<OutlinedButton>(find.byKey(_chooseKey)).onPressed,
        isNull,
      );
      await _drain(tester, () async {
        await expectLater(
          fixture.open(),
          throwsA(isA<OfflineDirectoryException>()),
        );
      });
      expect(fixture.openedPaths, isEmpty);
      expect(fixture.catalogSnapshots, isEmpty);
      await tester.runAsync(() async {
        final raw = await SharedPreferences.getInstance();
        await raw.reload();
        expect(raw.get(_directoryKey), isFalse);
        expect(await fixture.coordinator.defaultDirectory.exists(), isFalse);
      });
    },
  );

  testWidgets(
    'returning to default plans a fresh store and retains the old copy',
    (tester) async {
      late File retainedFile;
      final fixture = await _widgetFixture(
        tester,
        configure: (sandbox, defaultDirectory, preferences) async {
          final custom = Directory(p.join(sandbox.path, 'custom-active'));
          await custom.create(recursive: true);
          await File(
            p.join(custom.path, OfflineDirectoryCoordinator.markerName),
          ).writeAsString(jsonEncode({'version': 1, 'storeId': 'b' * 32}));
          await File(
            p.join(custom.path, 'manifest.json'),
          ).writeAsString(jsonEncode({'version': 1, 'entries': <Object?>[]}));
          await defaultDirectory.create(recursive: true);
          retainedFile = File(
            p.join(defaultDirectory.path, 'retained-copy.txt'),
          );
          await retainedFile.writeAsString('keep the former default snapshot');
          await preferences.setOfflineDirectoryJson(
            jsonEncode({
              'version': 1,
              'activePath': custom.path,
              'activeStoreId': 'b' * 32,
              'pending': null,
              'retainedRoots': [defaultDirectory.path],
            }),
          );
        },
      );
      final active = fixture.controller.activePath;
      await tester.pumpWidget(_host(fixture));
      expect(find.text('保留的旧副本'), findsOneWidget);
      await _tapAndFinish(tester, const ValueKey('offline-directory-default'));
      final plan = fixture.controller.pendingPlan!;
      expect(plan.sourcePath, active);
      expect(plan.targetPath, isNot(fixture.controller.defaultPath));
      expect(
        p.dirname(plan.targetPath),
        p.dirname(fixture.controller.defaultPath),
      );
      expect(
        p.basename(plan.targetPath),
        matches(r'^offline_audio_[a-f0-9]{32}$'),
      );
      expect(fixture.controller.activePath, active);
      expect(fixture.openedPaths, [active]);
      expect(find.byKey(_errorKey), findsNothing);
      await tester.runAsync(() async {
        expect(
          await retainedFile.readAsString(),
          'keep the former default snapshot',
        );
      });
    },
  );

  for (final width in [390.0, 1280.0]) {
    testWidgets('pending directory persists and fits both themes at $width', (
      tester,
    ) async {
      tester.view.physicalSize = Size(width, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      final fixture = await _widgetFixture(tester);
      final active = fixture.controller.activePath;
      final output = Platform.environment['TUNEBERTH_CAPTURE_DIR'];
      if (output != null) await tester.runAsync(_loadCaptureFonts);
      final boundary = GlobalKey();
      await tester.pumpWidget(
        _host(
          fixture,
          picker: () async => fixture.selectedParent,
          boundary: boundary,
          capture: output != null,
        ),
      );
      await _tapAndFinish(tester, _chooseKey);
      final plan = fixture.controller.pendingPlan!;
      expect(plan.targetPath, fixture.selectedTarget);
      expect(plan.sourcePath, active);
      expect(fixture.controller.activePath, active);
      expect(fixture.openedPaths, [active]);
      expect(fixture.catalogSnapshots, isEmpty);
      await tester.runAsync(() async {
        final raw = await SharedPreferences.getInstance();
        await raw.reload();
        final restored = OfflineDirectoryController(
          preferences: AppPreferences.fromSharedPreferences(raw),
          coordinator: OfflineDirectoryCoordinator(
            supportDirectory: fixture.coordinator.supportDirectory,
            defaultDirectory: fixture.coordinator.defaultDirectory,
          ),
          localLibraryRoots: () => const [],
        );
        try {
          expect(restored.activePath, active);
          expect(restored.pendingPlan!.id, plan.id);
          expect(restored.pendingPlan!.targetPath, plan.targetPath);
          expect(restored.pendingPlan!.storeId, plan.storeId);
        } finally {
          await restored.close();
        }
      });
      for (final light in [false, true]) {
        await tester.pumpWidget(
          _host(
            fixture,
            light: light,
            boundary: boundary,
            capture: output != null,
          ),
        );
        await tester.pumpAndSettle();
        expect(_pathText(tester, _currentKey), active);
        expect(_pathText(tester, _pendingKey), plan.targetPath);
        expect(find.text('重启后迁移到'), findsOneWidget);
        expect(find.byKey(_chooseKey), findsNothing);
        expect(find.byKey(_cancelKey), findsOneWidget);
        expect(find.byKey(_errorKey), findsNothing);
        expect(find.byType(CircularProgressIndicator), findsNothing);
        expect(tester.takeException(), isNull);
        if (output != null) {
          await _capture(
            tester,
            boundary,
            output,
            'directory-${width.toInt()}-${light ? 'light' : 'dark'}.png',
          );
        }
      }
    });
  }
}
