import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:tuneberth/app/app_dependencies.dart';
import 'package:tuneberth/app/app_theme.dart';
import 'package:tuneberth/core/storage/music_database.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/library/presentation/favorites_page.dart';
import 'package:tuneberth/features/library/presentation/library_page.dart';
import 'package:tuneberth/features/library/presentation/playlists_page.dart';
import 'package:tuneberth/shared/widgets/track_list_tile.dart';

Future<void> _drain(WidgetTester tester, Future<void> Function() action) async {
  var complete = false;
  Object? failure;
  StackTrace? trace;
  unawaited(
    Future<void>.sync(action).then(
      (_) => complete = true,
      onError: (Object error, StackTrace stack) {
        failure = error;
        trace = stack;
        complete = true;
      },
    ),
  );
  for (var i = 0; i < 300 && !complete; i++) {
    await tester.pump(const Duration(milliseconds: 16));
    if (!complete) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 1)),
      );
    }
  }
  expect(complete, isTrue);
  if (failure != null) Error.throwWithStackTrace(failure!, trace!);
  await tester.pumpAndSettle();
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
  expect(ready(), isTrue, reason: 'Removal did not reach its visible result');
  await tester.pumpAndSettle();
}

void main() {
  var fontsLoaded = false;
  late Directory directory;
  late MusicDatabase database;
  late AppDependencies deps;
  late List<MusicTrack> tracks;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('tuneberth-remove-ui-');
    final file = await File(p.join(directory.path, 'opened.wav'))
        .writeAsBytes([1, 2, 3]);
    final second = await File(p.join(directory.path, 'second.wav'))
        .writeAsBytes([4, 5, 6]);
    tracks = [
      MusicTrack(
        id: 'local:opened',
        sourceId: 'standalone:local:opened',
        sourceType: MusicSourceType.local,
        title: '从文件打开的夜航音乐',
        artist: '听泊',
        fileName: 'opened.wav',
        extension: 'wav',
        filePath: file.path,
      ),
      MusicTrack(
        id: 'local:second',
        sourceId: 'standalone:local:second',
        sourceType: MusicSourceType.local,
        title: '清晨',
        fileName: 'second.wav',
        extension: 'wav',
        filePath: second.path,
      ),
      const MusicTrack(
        id: 'local:folder',
        sourceId: 'music-folder',
        sourceType: MusicSourceType.local,
        title: '文件夹中的音乐',
      ),
    ];
    database = await MusicDatabase.openInMemory();
    await database.upsertTracks(tracks);
    await database.setFavorite(tracks.first.id, true);
    await database.recordPlayback(tracks.first.id, incrementPlayCount: true);
    deps = AppDependencies.createInMemory(database: database);
    await deps.libraryController.initialize();
    await deps.libraryController.createPlaylistWithTracks('保留的歌单', [
      tracks.first.id,
    ]);
  });

  tearDown(() async {
    await deps.dispose();
    await directory.delete(recursive: true);
  });

  Future<void> fonts(WidgetTester tester) async {
    if (fontsLoaded || Platform.environment['TUNEBERTH_CAPTURE_DIR'] == null) {
      return;
    }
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

  Future<void> capture(WidgetTester tester, GlobalKey key, String name) async {
    final target = Platform.environment['TUNEBERTH_CAPTURE_DIR'];
    if (target == null) return;
    final boundary =
        key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    await tester.runAsync(() async {
      final image = await boundary.toImage(pixelRatio: 1);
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

  Widget page(String name, bool compact) => switch (name) {
    'favorites' => FavoritesPage(
      libraryController: deps.libraryController,
      playbackCoordinator: deps.playbackCoordinator,
      onBrowseLibrary: () {},
      compact: compact,
    ),
    'playlist' => PlaylistsPage(
      libraryController: deps.libraryController,
      playbackCoordinator: deps.playbackCoordinator,
      onBrowseLibrary: () {},
      compact: compact,
    ),
    _ => LibraryPage(
      libraryController: deps.libraryController,
      playbackCoordinator: deps.playbackCoordinator,
      onManageSources: () {},
      compact: compact,
    ),
  };

  Future<GlobalKey> showPage(
    WidgetTester tester,
    String name, {
    double width = 390,
    bool light = false,
  }) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = Size(width, 844);
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      await _drain(tester, deps.dispose);
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });
    await fonts(tester);
    final base = light ? AppTheme.light : AppTheme.dark;
    final key = GlobalKey();
    await tester.pumpWidget(
      RepaintBoundary(
        key: key,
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
            appBar: AppBar(title: const Text('听泊 · 音乐库')),
            body: page(name, width < 880),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    if (name == 'playlist') {
      await tester.tap(find.text('保留的歌单'));
      await tester.pumpAndSettle();
    }
    return key;
  }

  Future<void> openRemoval(WidgetTester tester) async {
    final tile = find.byWidgetPredicate(
      (widget) => widget is TrackListTile && widget.track.id == tracks.first.id,
    );
    await tester.tap(
      find.descendant(of: tile, matching: find.byTooltip('更多操作')),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('从曲库移除'));
    await tester.pumpAndSettle();
  }

  for (final name in ['library', 'favorites', 'playlist']) {
    testWidgets('$name removal confirms and keeps the original file', (
      tester,
    ) async {
      await _drain(
        tester,
        () => deps.playbackCoordinator.playQueue(tracks.take(2).toList()),
      );
      final key = await showPage(tester, name);
      await openRemoval(tester);
      expect(find.textContaining('原音频文件会保留'), findsOneWidget);
      expect(find.textContaining('播放历史也会清除'), findsOneWidget);
      if (name == 'library') {
        await capture(tester, key, 'remove-import-390-dark');
      }
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(deps.libraryController.rawTracks, hasLength(3));
      expect(deps.playbackCoordinator.queue, hasLength(2));
      expect(deps.libraryController.isFavorite(tracks.first.id), isTrue);

      await openRemoval(tester);
      await tester.tap(
        find.byKey(const ValueKey('confirm-remove-imported-audio')),
      );
      await _until(
        tester,
        () =>
            deps.libraryController.rawTracks.length == 2 &&
            deps.playbackCoordinator.currentTrack?.id == tracks[1].id &&
            deps.playbackCoordinator.isPlaying,
      );
      expect(
        deps.libraryController.rawTracks.map((track) => track.id),
        isNot(contains(tracks.first.id)),
      );
      expect(deps.libraryController.isFavorite(tracks.first.id), isFalse);
      expect(deps.libraryController.playlists.single.trackIds, isEmpty);
      expect(deps.playbackCoordinator.currentTrack?.id, tracks[1].id);
      expect(deps.playbackCoordinator.isPlaying, isTrue);
      await tester.runAsync(() async {
        expect(await File(tracks.first.filePath).readAsBytes(), [1, 2, 3]);
        expect(
          (await database.getRecentHistory()).map((entry) => entry.trackId),
          isNot(contains(tracks.first.id)),
        );
      });
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('folder rows and mixed batches do not offer import removal', (
    tester,
  ) async {
    await showPage(tester, 'library');
    final folder = find.byWidgetPredicate(
      (widget) => widget is TrackListTile && widget.track.id == tracks.last.id,
    );
    await tester.tap(
      find.descendant(of: folder, matching: find.byTooltip('更多操作')),
    );
    await tester.pumpAndSettle();
    expect(find.text('从曲库移除'), findsNothing);
    await tester.tapAt(const Offset(8, 82));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('library-select-tracks')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('全选当前结果'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('批量操作'));
    await tester.pumpAndSettle();
    expect(find.text('从曲库移除所选'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('batch removal finishes when its final favorite rows disappear', (
    tester,
  ) async {
    await _drain(
      tester,
      () => deps.libraryController.setFavorites([tracks[1].id], true),
    );
    final boundary = await showPage(
      tester,
      'favorites',
      width: 1280,
      light: true,
    );
    await tester.tap(find.text('选择歌曲'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('全选当前结果'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('批量操作'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('从曲库移除所选'));
    await tester.pumpAndSettle();
    expect(find.textContaining('所选 2 首歌曲'), findsOneWidget);
    await capture(tester, boundary, 'remove-import-1280-light');
    await tester.tap(
      find.byKey(const ValueKey('confirm-remove-imported-audio')),
    );
    await _until(
      tester,
      () =>
          deps.libraryController.rawTracks.length == 1 &&
          find.text('还没有收藏的歌曲').evaluate().isNotEmpty,
    );
    expect(find.text('还没有收藏的歌曲'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
