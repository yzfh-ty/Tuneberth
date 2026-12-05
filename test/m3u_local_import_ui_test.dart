import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:tuneberth/app/app_dependencies.dart';
import 'package:tuneberth/app/app_theme.dart';
import 'package:tuneberth/core/storage/music_database.dart';
import 'package:tuneberth/features/library/data/local_audio_file_import.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/library/presentation/playlists_page.dart';

final class _SelectedFile extends PlatformFile {
  _SelectedFile(this.file, this.bytes);

  final File file;
  final Uint8List bytes;

  @override
  String get name => p.basename(file.path);
  @override
  Uri get uri => file.uri;
  @override
  Never get xFile => throw UnsupportedError('This fixture uses byte streams');
  @override
  int lengthSync() => bytes.length;
  @override
  Future<int> length() async => bytes.length;
  @override
  Future<Uint8List> readAsBytes() async => bytes;
  @override
  Stream<Uint8List> readAsByteStream() => Stream.value(bytes);
}

class _Picker extends FilePickerPlatform {
  PlatformFile? selected;
  int calls = 0;
  Object? error;

  @override
  Future<PlatformFile?> pickFile({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    int compressionQuality = 0,
    AndroidOptions androidOptions = const AndroidOptions(),
    DarwinOptions darwinOptions = const DarwinOptions(),
    WindowsOptions windowsOptions = const WindowsOptions(),
    LinuxOptions linuxOptions = const LinuxOptions(),
    WebOptions webOptions = const WebOptions(),
  }) async {
    calls++;
    if (error != null) throw error!;
    return selected;
  }
}

Future<void> _until(WidgetTester tester, bool Function() ready) async {
  for (var i = 0; i < 300 && !ready(); i++) {
    await tester.pump(const Duration(milliseconds: 16));
    if (!ready()) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 1)),
      );
    }
  }
  expect(ready(), isTrue, reason: 'M3U operation did not finish');
  await tester.pump(const Duration(milliseconds: 300));
}

Future<void> _pumpAction(
  WidgetTester tester,
  Future<void> Function() action, {
  required String description,
}) async {
  var completed = false;
  Object? failure;
  StackTrace? stackTrace;
  unawaited(
    Future<void>.sync(action).then(
      (_) => completed = true,
      onError: (Object error, StackTrace stack) {
        failure = error;
        stackTrace = stack;
        completed = true;
      },
    ),
  );
  for (var attempt = 0; attempt < 200 && !completed; attempt++) {
    await tester.pump(const Duration(milliseconds: 16));
    if (!completed) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 1)),
      );
    }
  }
  expect(completed, isTrue, reason: '$description did not complete');
  if (failure != null) Error.throwWithStackTrace(failure!, stackTrace!);
}

void main() {
  var fontsLoaded = false;
  late Directory directory;
  late AppDependencies deps;
  late MusicDatabase database;
  late FilePickerPlatform previous;
  late _Picker picker;
  late MusicTrack existing;
  late GlobalKey boundary;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('tuneberth-m3u-ui-');
    database = await MusicDatabase.openInMemory();
    final existingFile = await File(p.join(directory.path, 'existing.wav'))
        .writeAsBytes([1, 2, 3]);
    existing = MusicTrack(
      id: 'local:existing',
      sourceId: 'music-folder',
      sourceType: MusicSourceType.local,
      title: '已在曲库',
      fileName: 'existing.wav',
      extension: 'wav',
      filePath: existingFile.path,
    );
    await database.upsertTracks([existing]);
    deps = AppDependencies.createInMemory(database: database);
    await deps.libraryController.initialize();
    previous = FilePickerPlatform.instance;
    picker = _Picker();
    FilePickerPlatform.instance = picker;
  });

  tearDown(() async {
    FilePickerPlatform.instance = previous;
    await deps.dispose();
    await directory.delete(recursive: true);
  });

  Future<File> audio(String name) async =>
      File(p.join(directory.path, name)).writeAsBytes([1, 2, 3, 4]);

  Future<void> select(String content) async {
    final file = await File(p.join(directory.path, 'selected.m3u8'))
        .writeAsString(content);
    picker.selected = _SelectedFile(file, await file.readAsBytes());
  }

  Future<void> capture(WidgetTester tester, String name) async {
    final target = Platform.environment['TUNEBERTH_CAPTURE_DIR'];
    if (target == null) return;
    final render =
        boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    await tester.runAsync(() async {
      final image = await render.toImage(pixelRatio: 1);
      try {
        final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
        await Directory(target).create(recursive: true);
        await File(p.join(target, '$name.png'))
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
      try {
        await tester.pumpWidget(const SizedBox.shrink());
        // Disposal also drains continuations registered in the widget zone.
        // Pump that zone while allowing the real SQLite I/O to complete.
        await _pumpAction(
          tester,
          deps.dispose,
          description: 'M3U dependency disposal',
        );
      } finally {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
        tester.view.resetViewInsets();
      }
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
            body: PlaylistsPage(
              libraryController: deps.libraryController,
              playbackCoordinator: deps.playbackCoordinator,
              onBrowseLibrary: () {},
              compact: width < 880,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('import-m3u-button')));
    await _until(
      tester,
      () =>
          find
              .byKey(const ValueKey('m3u-import-options-dialog'))
              .evaluate()
              .isNotEmpty ||
          find.byType(SnackBar).evaluate().isNotEmpty,
    );
    expect(find.byType(CircularProgressIndicator), findsNothing);
  }

  testWidgets(
    'M3U imports referenced local files in order with partial failures',
    (tester) async {
      final first = await tester.runAsync(() => audio('夜航.wav'));
      final second = await tester.runAsync(() => audio('清晨.flac'));
      await tester.runAsync(() => audio('未选择.wav'));
      await tester.runAsync(
        () => select(
          '#EXTM3U\n#PLAYLIST:夜间歌单\n'
          '${p.basename(second!.path)}\nexisting.wav\nmissing.mp3\n'
          '${p.basename(second.path)}\nhttps://example.invalid/music.mp3\n'
          '${first!.uri}\nnotes.txt\n',
        ),
      );
      await show(tester);
      expect(find.text('同时导入 3 个本地音频文件'), findsOneWidget);
      expect(find.text('已匹配曲库中的 1 首歌曲。'), findsOneWidget);
      expect(deps.libraryController.rawTracks, hasLength(1));
      await capture(tester, 'm3u-import-390-dark');
      await tester.tap(find.byKey(const ValueKey('confirm-import-m3u')));
      await _until(tester, () => deps.libraryController.playlists.isNotEmpty);

      final library = deps.libraryController;
      final byPath = {
        for (final track in library.rawTracks) track.filePath: track,
      };
      expect(library.rawTracks, hasLength(3));
      final playlist = library.playlists.single;
      expect(playlist.name, '夜间歌单');
      expect(playlist.trackIds, [
        byPath[p.normalize(second!.path)]!.id,
        existing.id,
        byPath[p.normalize(first!.path)]!.id,
      ]);
      expect(
        library.rawTracks.where(LocalAudioFileImport.isStandalone),
        hasLength(2),
      );
      expect(library.localFolders, isEmpty);
      expect(deps.playbackCoordinator.queue, isEmpty);
      expect(find.textContaining('未匹配 3 项，忽略重复 1 项'), findsOneWidget);
      await tester.runAsync(() async {
        expect(
          (await database.getPlaylists()).single.trackIds,
          playlist.trackIds,
        );
        expect(await File(second.path).readAsBytes(), [1, 2, 3, 4]);
      });
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('canceling the M3U confirmation imports no files or playlist', (
    tester,
  ) async {
    await tester.runAsync(() => audio('new.wav'));
    await tester.runAsync(() => select('new.wav\nexisting.wav'));
    await show(tester);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(deps.libraryController.rawTracks.map((track) => track.id), [
      existing.id,
    ]);
    expect(deps.libraryController.playlists, isEmpty);
    expect(picker.calls, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('unchecking local import keeps the existing-library workflow', (
    tester,
  ) async {
    await tester.runAsync(() => audio('new.wav'));
    await tester.runAsync(() => select('new.wav\nexisting.wav'));
    await show(tester);
    await tester.tap(find.byKey(const ValueKey('m3u-import-local-files')));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.byKey(const ValueKey('confirm-import-m3u')));
    await _until(tester, () => deps.libraryController.playlists.isNotEmpty);
    expect(deps.libraryController.playlists.single.trackIds, [existing.id]);
    expect(deps.libraryController.rawTracks, hasLength(1));
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'cancel after file commit retains songs without creating playlist',
    (tester) async {
      await tester.runAsync(() => audio('new.wav'));
      await tester.runAsync(() => select('new.wav\nexisting.wav'));
      await show(tester);
      var cancelled = false;
      void cancelAfterCommit() {
        if (!cancelled && deps.libraryController.rawTracks.length > 1) {
          cancelled = true;
          deps.libraryController.cancelScan();
        }
      }

      deps.libraryController.addListener(cancelAfterCommit);
      addTearDown(
        () => deps.libraryController.removeListener(cancelAfterCommit),
      );
      await tester.tap(find.byKey(const ValueKey('confirm-import-m3u')));
      await _until(
        tester,
        () => find.textContaining('未创建歌单').evaluate().isNotEmpty,
      );
      expect(cancelled, isTrue);
      expect(deps.libraryController.rawTracks, hasLength(2));
      expect(deps.libraryController.playlists, isEmpty);
      await tester.runAsync(() async {
        expect(await database.getAllTracks(), hasLength(2));
        expect(await database.getPlaylists(), isEmpty);
      });
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('an unmatched playlist requires selecting local file import', (
    tester,
  ) async {
    await tester.runAsync(() => audio('new.wav'));
    await tester.runAsync(() => select('new.wav'));
    await show(tester);
    final option = find.byType(CheckboxListTile);
    await tester.tap(option);
    await tester.pump(const Duration(milliseconds: 300));
    expect(
      tester
          .widget<FilledButton>(
            find.byKey(const ValueKey('confirm-import-m3u')),
          )
          .onPressed,
      isNull,
    );
    expect(find.text('请勾选本地音频文件，才能导入此歌单。'), findsOneWidget);
    expect(deps.libraryController.playlists, isEmpty);
    await tester.tap(option);
    await tester.pump();
    expect(
      tester
          .widget<FilledButton>(
            find.byKey(const ValueKey('confirm-import-m3u')),
          )
          .onPressed,
      isNotNull,
    );
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(deps.libraryController.rawTracks, hasLength(1));
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'all missing files report failure without saving an empty playlist',
    (tester) async {
      await tester.runAsync(() => select('missing.wav'));
      await show(tester);
      await tester.tap(find.byKey(const ValueKey('confirm-import-m3u')));
      await _until(
        tester,
        () => find.textContaining('未找到可添加到歌单的歌曲').evaluate().isNotEmpty,
      );
      expect(deps.libraryController.playlists, isEmpty);
      expect(deps.libraryController.rawTracks, hasLength(1));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'HLS rejects before the import dialog and picker errors stay safe',
    (tester) async {
      await tester.runAsync(() => select('#EXTM3U\n#EXT-X-VERSION:3\na.ts'));
      await show(tester);
      expect(
        find.byKey(const ValueKey('m3u-import-options-dialog')),
        findsNothing,
      );
      expect(find.textContaining('暂不支持 HLS'), findsOneWidget);
      picker.error = FileSystemException(
        'private network credential',
        directory.path,
      );
      await tester.tap(find.byKey(const ValueKey('import-m3u-button')));
      await tester.pumpAndSettle();
      expect(find.text('歌单操作失败，请检查文件格式和访问权限后重试。'), findsOneWidget);
      expect(find.textContaining('private network credential'), findsNothing);
      expect(deps.libraryController.rawTracks, hasLength(1));
      expect(deps.libraryController.playlists, isEmpty);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('M3U confirmation fits above the mobile keyboard', (
    tester,
  ) async {
    await tester.runAsync(() => audio('new.wav'));
    await tester.runAsync(() => select('existing.wav\nnew.wav'));
    await show(tester);
    tester.view.viewInsets = const FakeViewPadding(bottom: 300);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    final confirm = find.byKey(const ValueKey('confirm-import-m3u'));
    expect(tester.getBottomRight(confirm).dy, lessThanOrEqualTo(544));
    expect(tester.getTopLeft(confirm).dy, greaterThanOrEqualTo(0));
    expect(tester.takeException(), isNull);
    await capture(tester, 'm3u-import-390-keyboard-dark');
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(deps.libraryController.playlists, isEmpty);
  });

  testWidgets('M3U confirmation uses the existing desktop light theme', (
    tester,
  ) async {
    await tester.runAsync(() => audio('new.wav'));
    await tester.runAsync(() => select('existing.wav\nnew.wav'));
    await show(tester, width: 1280, light: true);
    expect(
      find.byKey(const ValueKey('m3u-import-options-dialog')),
      findsOneWidget,
    );
    await capture(tester, 'm3u-import-1280-light');
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });
}
