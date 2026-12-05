import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:tuneberth/app/app_dependencies.dart';
import 'package:tuneberth/app/app_theme.dart';
import 'package:tuneberth/core/storage/music_database.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/playback/presentation/playback_history_sheet.dart';

import 'playback_session_and_queue_test.dart' show SessionTestEngine;

Future<void> _until(WidgetTester tester, bool Function() ready) async {
  for (var i = 0; i < 300 && !ready(); i++) {
    await tester.pump(const Duration(milliseconds: 16));
    if (!ready()) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 1)),
      );
    }
  }
  expect(ready(), isTrue, reason: 'History operation did not complete');
  await tester.pumpAndSettle();
}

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
  await _until(tester, () => complete);
  if (failure != null) Error.throwWithStackTrace(failure!, trace!);
}

void main() {
  var fontsLoaded = false;
  late Directory directory;
  late MusicDatabase database;
  late Database sql;
  late AppDependencies deps;
  late SessionTestEngine engine;
  late List<MusicTrack> tracks;
  late GlobalKey boundary;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('tuneberth-history-ui-');
    final audio = await File(p.join(directory.path, 'fixture.wav'))
        .writeAsBytes([0]);
    tracks = [
      for (var i = 0; i < 2; i++)
        MusicTrack(
          id: 'local:history-$i',
          sourceId: 'music-folder',
          sourceType: MusicSourceType.local,
          title: i == 0 ? '夜航音乐' : '清晨与很长很长的沿途风景',
          artist: i == 0 ? '听泊' : '一位名称很长的独立音乐人',
          filePath: audio.path,
          extension: 'wav',
          duration: const Duration(minutes: 3),
        ),
    ];
    final dbPath = p.join(directory.path, 'library.db');
    database = await MusicDatabase.open(customPath: dbPath);
    // A separate real SQLite connection injects storage failures. Production
    // dependencies still use their normal repository and coordinator methods.
    sql = await databaseFactoryFfi.openDatabase(
      dbPath,
      options: OpenDatabaseOptions(singleInstance: false),
    );
    await database.upsertTracks(tracks);
    await database.setFavorite(tracks.first.id, true);
    await database.createPlaylistWithTracks('保留的歌单', [tracks.first.id]);
    for (final track in tracks) {
      await database.recordPlayback(
        track.id,
        positionMs: 42000,
        incrementPlayCount: true,
      );
    }
    engine = SessionTestEngine();
    deps = AppDependencies.createInMemory(
      database: database,
      playbackEngine: engine,
    );
    await deps.libraryController.initialize();
  });

  tearDown(() async {
    await deps.dispose();
    await sql.close();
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
    bool expectError = false,
  }) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = Size(width, 844);
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      await _drain(tester, deps.dispose);
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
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
            appBar: AppBar(title: const Text('听泊 · 音乐库')),
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () =>
                    showPlaybackHistory(context, deps.playbackCoordinator),
                child: const Text('打开最近播放'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开最近播放'));
    await _until(
      tester,
      () => expectError
          ? find.byKey(const ValueKey('history-retry')).evaluate().isNotEmpty
          : find
                .byKey(ValueKey('history-track-${tracks.first.id}'))
                .evaluate()
                .isNotEmpty,
    );
  }

  Future<void> chooseDelete(WidgetTester tester, String trackId) async {
    await tester.tap(find.byKey(ValueKey('history-menu-$trackId')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('history-delete-menu-item')));
    await tester.pumpAndSettle();
    expect(find.text('删除播放记录？'), findsOneWidget);
  }

  Future<void> confirm(WidgetTester tester) async {
    await tester.tap(find.byKey(const ValueKey('confirm-history-remove')));
  }

  Future<void> preservedLibrary() async {
    expect(
      (await database.getAllTracks()).map((track) => track.id),
      containsAll(tracks.map((track) => track.id)),
    );
    expect(await database.getFavoriteIds(), {tracks.first.id});
    expect((await database.getPlaylists()).single.trackIds, [tracks.first.id]);
  }

  testWidgets('single history removal preserves playback and collections', (
    tester,
  ) async {
    await _drain(
      tester,
      () => deps.playbackCoordinator.playQueue(tracks, startIndex: 0),
    );
    final playback = deps.playbackCoordinator;
    final queue = playback.queue.map((track) => track.id).toList();
    final status = playback.status;
    final position = playback.position;
    final loads = engine.loads.length;
    final plays = engine.plays;
    await show(tester);
    await chooseDelete(tester, tracks.first.id);
    expect(find.textContaining('此操作不影响当前播放、曲库、收藏或播放队列。'), findsOneWidget);
    await confirm(tester);
    await _until(tester, () => find.text('已删除播放记录。').evaluate().isNotEmpty);
    expect(
      find.byKey(ValueKey('history-track-${tracks.first.id}')),
      findsNothing,
    );
    expect(playback.queue.map((track) => track.id), queue);
    expect(playback.queueIndex, 0);
    expect(playback.currentTrack?.id, tracks.first.id);
    expect(playback.status, status);
    expect(playback.position, position);
    expect(engine.loads, hasLength(loads));
    expect(engine.plays, plays);
    expect(engine.pauses, 0);
    expect(engine.seeks, 0);
    await tester.runAsync(() async {
      expect(
        (await database.getRecentHistory(limit: 500))
            .map((entry) => entry.trackId),
        [tracks.last.id],
      );
      await preservedLibrary();
    });
    expect(tester.takeException(), isNull);
  });

  testWidgets('canceling single deletion and clear leaves history unchanged', (
    tester,
  ) async {
    await show(tester);
    await chooseDelete(tester, tracks.first.id);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('history-clear-button')));
    await tester.pumpAndSettle();
    expect(find.text('清空全部播放记录？'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    await tester.runAsync(() async {
      expect(await database.getRecentHistory(limit: 500), hasLength(2));
      await preservedLibrary();
    });
    expect(engine.loads, isEmpty);
    expect(deps.playbackCoordinator.queue, isEmpty);
    expect(tester.takeException(), isNull);
  });

  for (final clear in [false, true]) {
    testWidgets(
      '${clear ? 'clear' : 'single deletion'} failure stays safe and can retry',
      (tester) async {
        await tester.runAsync(() async {
          await sql.execute('''
            CREATE TRIGGER reject_history_delete BEFORE DELETE ON play_history
            BEGIN SELECT RAISE(ABORT, 'private fixture storage detail'); END
          ''');
        });
        await show(tester);
        if (clear) {
          await tester.tap(find.byKey(const ValueKey('history-clear-button')));
          await tester.pumpAndSettle();
        } else {
          await chooseDelete(tester, tracks.first.id);
        }
        await confirm(tester);
        final message = clear ? '未能清空播放记录，请重试。' : '未能删除播放记录，请重试。';
        await _until(tester, () => find.text(message).evaluate().isNotEmpty);
        expect(find.textContaining('private fixture'), findsNothing);
        expect(
          find.byKey(ValueKey('history-track-${tracks.first.id}')),
          findsOneWidget,
        );
        await tester.runAsync(() async {
          expect(await database.getRecentHistory(limit: 500), hasLength(2));
          await sql.execute('DROP TRIGGER reject_history_delete');
        });
        await tester.tap(find.byKey(const ValueKey('history-retry')));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('history-confirm-dialog')),
          findsOneWidget,
        );
        await confirm(tester);
        await _until(
          tester,
          () => find
              .text(clear ? '已清空全部播放记录。' : '已删除播放记录。')
              .evaluate()
              .isNotEmpty,
        );
        await tester.runAsync(() async {
          expect(
            await database.getRecentHistory(limit: 500),
            hasLength(clear ? 0 : 1),
          );
          await preservedLibrary();
        });
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets('history load failure exposes a working retry', (tester) async {
    await tester.runAsync(
      () => sql.execute('ALTER TABLE play_history RENAME TO held_play_history'),
    );
    await show(tester, expectError: true);
    expect(find.text('读取播放历史失败，请重试。'), findsOneWidget);
    expect(
      tester
          .widget<TextButton>(
            find.byKey(const ValueKey('history-clear-button')),
          )
          .onPressed,
      isNull,
    );
    await tester.runAsync(
      () => sql.execute('ALTER TABLE held_play_history RENAME TO play_history'),
    );
    await tester.tap(find.byKey(const ValueKey('history-retry')));
    await _until(
      tester,
      () => find
          .byKey(ValueKey('history-track-${tracks.first.id}'))
          .evaluate()
          .isNotEmpty,
    );
    expect(find.byKey(const ValueKey('history-retry')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('removing the last history row shows empty state', (
    tester,
  ) async {
    await tester.runAsync(() => database.removeHistory(tracks.last.id));
    await show(tester);
    await chooseDelete(tester, tracks.first.id);
    await confirm(tester);
    await _until(tester, () => find.text('还没有播放记录').evaluate().isNotEmpty);
    expect(
      tester
          .widget<TextButton>(
            find.byKey(const ValueKey('history-clear-button')),
          )
          .onPressed,
      isNull,
    );
    await tester.runAsync(() async {
      expect(await database.getRecentHistory(limit: 500), isEmpty);
    });
    expect(tester.takeException(), isNull);
  });

  testWidgets('clear removes history beyond the visible 100-row limit', (
    tester,
  ) async {
    await tester.runAsync(() async {
      final extra = [
        for (var i = 2; i < 105; i++)
          tracks.first.copyWith(id: 'local:history-$i', title: '沿途第 $i 首'),
      ];
      await database.upsertTracks(extra);
      for (final track in extra) {
        await database.recordPlayback(track.id, incrementPlayCount: true);
      }
      // Keep the normal fixture row in the first visible page for show().
      await database.recordPlayback(tracks.first.id, positionMs: 42000);
      expect(await database.getRecentHistory(limit: 500), hasLength(105));
    });
    await show(tester);
    await _drain(tester, () async {
      expect(await deps.playbackCoordinator.recentHistory(), hasLength(100));
    });
    await tester.tap(find.byKey(const ValueKey('history-clear-button')));
    await tester.pumpAndSettle();
    expect(find.text('清空全部播放记录？'), findsOneWidget);
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('history-confirm-dialog')),
        matching: find.textContaining('100'),
      ),
      findsNothing,
    );
    await confirm(tester);
    await _until(tester, () => find.text('还没有播放记录').evaluate().isNotEmpty);
    await tester.runAsync(() async {
      expect(await database.getRecentHistory(limit: 500), isEmpty);
      expect(await database.getAllTracks(), hasLength(105));
      await preservedLibrary();
    });
    expect(engine.loads, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('tapping a history row still resumes playback and closes sheet', (
    tester,
  ) async {
    await show(tester);
    await tester.tap(find.byKey(ValueKey('history-track-${tracks.first.id}')));
    await _until(
      tester,
      () =>
          find
              .byKey(const ValueKey('playback-history-sheet'))
              .evaluate()
              .isEmpty &&
          engine.plays == 1,
    );
    expect(deps.playbackCoordinator.currentTrack?.id, tracks.first.id);
    expect(engine.loads.single, const Duration(seconds: 42));
    expect(tester.takeException(), isNull);
  });

  for (final width in [390.0, 1280.0]) {
    final light = width == 1280;
    final suffix = '${width.toInt()}-${light ? 'light' : 'dark'}';
    testWidgets('history controls and confirmations fit $suffix', (
      tester,
    ) async {
      await show(tester, width: width, light: light);
      await capture(tester, 'history-$suffix');
      await chooseDelete(tester, tracks.first.id);
      final dialog = tester.widget<AlertDialog>(
        find.byKey(const ValueKey('history-confirm-dialog')),
      );
      expect(
        dialog.backgroundColor,
        light ? Colors.white : const Color(0xFF161618),
      );
      final button = find.byKey(const ValueKey('confirm-history-remove'));
      expect(tester.getBottomRight(button).dy, lessThanOrEqualTo(844));
      expect(tester.getTopLeft(button).dx, greaterThanOrEqualTo(0));
      expect(tester.getBottomRight(button).dx, lessThanOrEqualTo(width));
      await capture(tester, 'history-remove-$suffix');
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('history-clear-button')));
      await tester.pumpAndSettle();
      await capture(tester, 'history-clear-$suffix');
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });
  }
}
