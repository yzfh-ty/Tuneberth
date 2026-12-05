import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tuneberth/app/app_dependencies.dart';
import 'package:tuneberth/app/app_theme.dart';
import 'package:tuneberth/core/network/open115_client.dart';
import 'package:tuneberth/core/storage/app_preferences.dart';
import 'package:tuneberth/core/storage/music_database.dart';
import 'package:tuneberth/features/library/domain/lyrics_parser.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/playback/presentation/now_playing_sheet.dart';
import 'package:tuneberth/features/playback/presentation/playback_shortcuts.dart';

import 'playback_session_and_queue_test.dart' show SessionTestEngine;

void main() {
  late AppDependencies deps;
  late SessionTestEngine engine;
  late Directory directory;
  late List<MusicTrack> tracks;
  var captureFontLoaded = false;

  Future<void> initialize({
    MusicDatabase? database,
    WidgetTester? tester,
  }) async {
    SharedPreferences.setMockInitialValues({});
    final preferences = AppPreferences.fromSharedPreferences(
      await SharedPreferences.getInstance(),
    );
    late File file;
    Future<void> createFiles() async {
      directory = await Directory.systemTemp.createTemp(
        'tuneberth-experience-',
      );
      file = await File('${directory.path}/a.wav').writeAsBytes([0]);
      if (Platform.environment['TUNEBERTH_CAPTURE_DIR'] != null &&
          !captureFontLoaded) {
        final icons = FontLoader('MaterialIcons')
          ..addFont(rootBundle.load('fonts/MaterialIcons-Regular.otf'));
        await icons.load();
        final font = File('C:/Windows/Fonts/msyh.ttc');
        if (await font.exists()) {
          final bytes = await font.readAsBytes();
          final loader = FontLoader('Microsoft YaHei')
            ..addFont(Future.value(ByteData.sublistView(bytes)));
          await loader.load();
          captureFontLoaded = true;
        }
      }
    }

    if (tester == null) {
      await createFiles();
    } else {
      // Only actual I/O leaves FakeAsync. Coordinator persistence futures and
      // mock preferences must be created and advanced in the widget test zone.
      await tester.runAsync(createFiles);
    }
    tracks = [
      for (var i = 0; i < 4; i++)
        MusicTrack(
          id: 'local:experience-$i',
          sourceId: 'test',
          sourceType: MusicSourceType.local,
          title: 'Song $i',
          artist: 'Test artist',
          filePath: file.path,
          duration: const Duration(minutes: 3),
          extension: 'wav',
          lyrics: [
            for (var l = 0; l < 50; l++)
              '[00:${l.toString().padLeft(2, '0')}.00]Lyric line $l',
          ].join('\n'),
        ),
    ];
    engine = SessionTestEngine();
    deps = AppDependencies.createInMemory(
      database: database,
      playbackEngine: engine,
      preferences: preferences,
      open115Client: Open115Client(
        httpClient: MockClient((_) async => http.Response('blocked', 500)),
      ),
    );
    if (database != null) await database.upsertTracks(tracks);
    deps.libraryController.seedTracksForTesting(tracks);
  }

  Future<void> close() async {
    await deps.dispose();
    await directory.delete(recursive: true);
  }

  Future<void> pumpUntil(
    WidgetTester tester,
    bool Function() isComplete, {
    required String description,
  }) async {
    for (var attempt = 0; attempt < 200 && !isComplete(); attempt++) {
      await tester.pump(const Duration(milliseconds: 16));
      if (!isComplete()) {
        // A local file check may finish on the real event loop, then enqueue
        // its continuation back into FakeAsync for the next pump.
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 1)),
        );
      }
    }
    expect(isComplete(), isTrue, reason: '$description did not complete');
  }

  Future<void> pumpAction(
    WidgetTester tester,
    Future<void> Function() action, {
    required String description,
  }) async {
    var completed = false;
    Object? failure;
    StackTrace? stackTrace;
    unawaited(
      Future<void>.sync(action).then(
        (_) {
          completed = true;
        },
        onError: (Object error, StackTrace stack) {
          failure = error;
          stackTrace = stack;
          completed = true;
        },
      ),
    );
    await pumpUntil(tester, () => completed, description: description);
    if (failure != null) Error.throwWithStackTrace(failure!, stackTrace!);
  }

  Future<void> closeWidget(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await pumpAction(tester, deps.dispose, description: 'dependency disposal');
    await tester.runAsync(() => directory.delete(recursive: true));
  }

  Future<void> capture(
    WidgetTester tester,
    GlobalKey boundary,
    Size size,
    String name,
  ) async {
    final destination = Platform.environment['TUNEBERTH_CAPTURE_DIR'];
    if (destination == null) return;
    await tester.pumpAndSettle();
    final render =
        boundary.currentContext!.findRenderObject() as RenderRepaintBoundary;
    await tester.runAsync(() async {
      final image = await render.toImage(pixelRatio: 1);
      try {
        final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
        await Directory(destination).create(recursive: true);
        await File('$destination/$name-${size.width.toInt()}.png')
            .writeAsBytes(bytes!.buffer.asUint8List());
      } finally {
        image.dispose();
      }
    });
  }

  Widget host(Widget child) => MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: captureFontLoaded
        ? AppTheme.dark.copyWith(
            textTheme: AppTheme.dark.textTheme.apply(
              fontFamily: 'Microsoft YaHei',
            ),
            primaryTextTheme: AppTheme.dark.primaryTextTheme.apply(
              fontFamily: 'Microsoft YaHei',
            ),
          )
        : AppTheme.dark,
    locale: const Locale('zh', 'CN'),
    localizationsDelegates: GlobalMaterialLocalizations.delegates,
    supportedLocales: const [Locale('zh', 'CN')],
    home: Scaffold(body: child),
  );

  test('LRC offset after timestamps is applied to the entire document', () {
    final lyrics = LyricsParser.parse(
      '[00:01.00]first\n[offset:500]\n[00:02.00]second',
    );
    expect(lyrics.lines.map((line) => line.timestamp!.inMilliseconds), [
      1500,
      2500,
    ]);
  });

  test(
    'history saves pause, seek and close precisely and resumes safely',
    () async {
      await initialize(database: await MusicDatabase.openInMemory());
      addTearDown(close);
      final p = deps.playbackCoordinator;
      await p.playQueue(tracks);
      await Future<void>.delayed(Duration.zero);
      await p.seek(const Duration(seconds: 37));
      await p.pause();
      final history = await p.recentHistory();
      expect(history.single.entry.lastPositionMs, 37000);
      expect(history.single.entry.playCount, 1);
      await p.playQueue(tracks, startIndex: 1);
      await Future<void>.delayed(Duration.zero);
      await p.seek(const Duration(seconds: 12));
      await p.close();
      // The coordinator's admission is closed. Verify its final durable write
      // through the still-owned repository, before composition closes SQLite.
      final savedHistory = await deps.libraryRepository!.getRecentHistory();
      expect(savedHistory.first.trackId, tracks[1].id);
      expect(savedHistory.first.lastPositionMs, 12000);
      expect(savedHistory.first.playCount, 1);
      expect(savedHistory.last.lastPositionMs, 37000);
    },
  );

  test('lyric adjustment persists per track, clamps and seeks the audible timestamp', () async {
    await initialize();
    addTearDown(close);
    final p = deps.playbackCoordinator;
    p.addToQueue(tracks[0]);
    await p.seek(const Duration(seconds: 10));
    await p.setLyricOffset(const Duration(milliseconds: 500));
    expect(p.activeLyricIndex, 9);
    await p.seekLyric(const Duration(seconds: 8));
    expect(p.position, const Duration(milliseconds: 8500));
    await p.setLyricOffset(const Duration(minutes: 10));
    expect(p.lyricOffset, const Duration(seconds: 30));
    p.playNext(tracks[1]);
    await p.playQueueIndex(1);
    expect(p.lyricOffset, Duration.zero);
    await p.playQueueIndex(0);
    expect(p.lyricOffset, const Duration(seconds: 30));
  });

  for (final size in [const Size(390, 844), const Size(1280, 800)]) {
    testWidgets('queue, sleep and lyrics controls work at ${size.width}', (
      tester,
    ) async {
      await initialize(tester: tester);
      addTearDown(() async {
        try {
          await closeWidget(tester);
        } finally {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        }
      });
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = size;
      for (final track in tracks) {
        deps.playbackCoordinator.addToQueue(track);
      }
      final boundary = GlobalKey();
      await tester.pumpWidget(
        RepaintBoundary(
          key: boundary,
          child: host(
            NowPlayingSheet(
              coordinator: deps.playbackCoordinator,
              libraryController: deps.libraryController,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      await capture(tester, boundary, size, 'overview');
      await tester.ensureVisible(
        find.byKey(const ValueKey('sleep-timer-menu')),
      );
      await tester.tap(find.byKey(const ValueKey('sleep-timer-menu')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('播完当前歌曲'));
      await tester.pumpAndSettle();
      expect(deps.playbackCoordinator.sleepAfterCurrentTrack, isTrue);
      await tester.tap(find.text('播放队列'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('队列操作').at(1));
      await tester.pumpAndSettle();
      await tester.tap(find.text('下移'));
      await tester.pumpAndSettle();
      expect(deps.playbackCoordinator.queue.map((t) => t.id), [
        tracks[0].id,
        tracks[2].id,
        tracks[1].id,
        tracks[3].id,
      ]);
      expect(engine.plays, 0);
      await capture(tester, boundary, size, 'queue');
      await tester.tap(find.text('歌词'));
      await tester.pumpAndSettle();
      await pumpAction(
        tester,
        () => deps.playbackCoordinator.seek(const Duration(seconds: 30)),
        description: 'seek with queued session persistence',
      );
      await tester.pumpAndSettle();
      expect(deps.playbackCoordinator.position, const Duration(seconds: 30));
      final scrollable = tester.state<ScrollableState>(
        find.descendant(
          of: find.byKey(const ValueKey('lyrics-list')),
          matching: find.byType(Scrollable),
        ),
      );
      expect(scrollable.position.pixels, greaterThan(1000));
      await tester.tap(find.byTooltip('歌词延后 0.5 秒'));
      await tester.pumpAndSettle();
      expect(
        deps.playbackCoordinator.lyricOffset,
        const Duration(milliseconds: 500),
      );
      expect(tester.takeException(), isNull);
      await capture(tester, boundary, size, 'lyrics');
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets('desktop shortcuts work without stealing text entry', (
    tester,
  ) async {
    await initialize(tester: tester);
    final focus = FocusNode();
    final textFocus = FocusNode();
    addTearDown(() async {
      try {
        await closeWidget(tester);
      } finally {
        focus.dispose();
        textFocus.dispose();
      }
    });
    final p = deps.playbackCoordinator;
    for (final track in tracks) {
      p.addToQueue(track);
    }
    await tester.pumpWidget(
      host(
        PlaybackShortcuts(
          playback: p,
          child: Column(
            children: [
              Focus(focusNode: focus, child: const Text('Player')),
              TextField(focusNode: textFocus),
            ],
          ),
        ),
      ),
    );
    focus.requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await pumpUntil(
      tester,
      () => engine.plays == 1,
      description: 'Space playback shortcut',
    );
    await tester.pump();
    expect(engine.plays, 1);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await pumpUntil(
      tester,
      () => p.queueIndex == 1,
      description: 'Ctrl+Right queue shortcut',
    );
    expect(p.queueIndex, 1);
    textFocus.requestFocus();
    await tester.pump();
    final pauses = engine.pauses;
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();
    expect(engine.pauses, pauses);
    expect(p.queueIndex, 1);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
