import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/app/app_dependencies.dart';
import 'package:tuneberth/app/app_theme.dart';
import 'package:tuneberth/core/storage/music_database.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/library/presentation/favorites_page.dart';
import 'package:tuneberth/features/library/presentation/playlists_page.dart';
import 'package:tuneberth/features/library/presentation/track_batch_bar.dart';
import 'package:tuneberth/features/offline/data/offline_download_manager.dart';
import 'package:tuneberth/features/offline/domain/offline_download.dart';
import 'package:tuneberth/features/offline/domain/offline_downloads.dart';
import 'package:tuneberth/shared/widgets/track_list_tile.dart';

const _tracks = [
  MusicTrack(
    id: 'local:a',
    sourceId: '/music',
    sourceType: MusicSourceType.local,
    title: '夜航 Ocean',
    artist: 'Wave',
    album: '月色中的海岸',
    filePath: '/music/a.mp3',
  ),
  MusicTrack(
    id: 'local:b',
    sourceId: '/music',
    sourceType: MusicSourceType.local,
    title: '清晨 Rain',
    artist: 'Sky',
    album: 'Morning',
    filePath: '/music/b.mp3',
  ),
  MusicTrack(
    id: 'local:c',
    sourceId: '/music',
    sourceType: MusicSourceType.local,
    title: '远行 Ocean reprise',
    artist: 'Wave',
    album: '漫长旅途中的声音',
    filePath: '/music/c.mp3',
  ),
];

class _DownloadQueue extends OfflineDownloadManager {
  _DownloadQueue()
    : super(
        directory: Directory('unused-batch-fixture'),
        resolveSource: (_, _) async =>
            throw UnsupportedError('No network in this fixture'),
        accountId: () => 'fixture',
        sessionEpoch: () => 0,
      );

  final records = <String, OfflineDownload>{};
  final enqueued = <String>[];
  final retried = <String>[];
  final failures = <String>{};
  int batchCalls = 0;
  OfflineConnectionState connection = OfflineConnectionState.ready;

  // This in-memory queue models a connected owner without opening storage.
  @override
  OfflineConnectionState get connectionState =>
      super.connectionState == OfflineConnectionState.closed
      ? OfflineConnectionState.closed
      : connection;

  @override
  Future<OfflineEnqueueBatchResult> enqueueBatch(
    Iterable<MusicTrack> tracks,
  ) async {
    batchCalls++;
    var accepted = 0;
    var skipped = 0;
    var failed = 0;
    final seen = <String>{};
    for (final track in tracks) {
      final entry = entryFor(track);
      if (!track.isCloud ||
          !seen.add(track.id) ||
          (entry?.isActive ?? false) ||
          (entry?.isComplete ?? false)) {
        skipped++;
        continue;
      }
      try {
        if (entry == null) {
          await enqueue(track);
        } else {
          await retry(entry.id);
        }
        accepted++;
      } catch (_) {
        failed++;
      }
    }
    return OfflineEnqueueBatchResult(
      accepted: accepted,
      skipped: skipped,
      failed: failed,
    );
  }

  @override
  OfflineDownload? entryFor(MusicTrack track) => records[track.id];

  @override
  Future<void> enqueue(MusicTrack track) async {
    enqueued.add(track.id);
    if (failures.contains(track.id)) throw StateError('Injected queue failure');
    records[track.id] = OfflineDownload(
      id: 'queue:${track.id}',
      accountId: 'fixture',
      track: track,
      status: OfflineDownloadStatus.queued,
      filePath: 'unopened-fixture',
    );
  }

  @override
  Future<void> retry(String id) async {
    retried.add(id);
    final entry = records.values.singleWhere((entry) => entry.id == id);
    records[entry.track.id] = entry.copyWith(
      status: OfflineDownloadStatus.queued,
    );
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
  for (var i = 0; i < 300 && !done; i++) {
    await tester.pump(const Duration(milliseconds: 16));
    if (!done) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 1)),
      );
    }
  }
  expect(done, isTrue);
  if (failure != null) Error.throwWithStackTrace(failure!, trace!);
  await tester.pumpAndSettle();
}

void main() {
  var fontsLoaded = false;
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

  Widget host(Widget page, {bool light = false, GlobalKey? boundary}) {
    final base = light ? AppTheme.light : AppTheme.dark;
    return RepaintBoundary(
      key: boundary,
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: fontsLoaded
            ? base.copyWith(
                textTheme: base.textTheme.apply(fontFamily: 'Microsoft YaHei'),
              )
            : base,
        localizationsDelegates: GlobalMaterialLocalizations.delegates,
        supportedLocales: const [Locale('zh', 'CN')],
        locale: const Locale('zh', 'CN'),
        home: Scaffold(
          appBar: AppBar(title: const Text('听泊 · 收藏与歌单')),
          body: page,
        ),
      ),
    );
  }

  Future<void> capture(
    WidgetTester tester,
    GlobalKey boundary,
    String name,
  ) async {
    final target = Platform.environment['TUNEBERTH_CAPTURE_DIR'];
    if (target == null) return;
    await tester.runAsync(() async {
      final render =
          boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
      final image = await render.toImage(pixelRatio: 1);
      try {
        final data = await image.toByteData(format: ui.ImageByteFormat.png);
        await Directory(target).create(recursive: true);
        await File('$target/$name.png')
            .writeAsBytes(data!.buffer.asUint8List());
      } finally {
        image.dispose();
      }
    });
  }

  Future<AppDependencies> setup(
    WidgetTester tester, {
    MusicDatabase? database,
  }) async {
    final deps = AppDependencies.createInMemory(database: database);
    deps.libraryController.seedTracksForTesting(_tracks);
    await _drain(
      tester,
      () => deps.libraryController.setFavorites(
        _tracks.map((track) => track.id),
        true,
      ),
    );
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      await _drain(tester, deps.dispose);
    });
    return deps;
  }

  Widget favorites(AppDependencies deps, {bool compact = true}) =>
      FavoritesPage(
        libraryController: deps.libraryController,
        playbackCoordinator: deps.playbackCoordinator,
        onBrowseLibrary: () {},
        compact: compact,
      );
  Widget playlists(AppDependencies deps, {bool compact = true}) =>
      PlaylistsPage(
        libraryController: deps.libraryController,
        playbackCoordinator: deps.playbackCoordinator,
        onBrowseLibrary: () {},
        compact: compact,
      );

  Future<void> chooseBatch(WidgetTester tester, String label) async {
    await tester.tap(find.text('批量操作'));
    await tester.pumpAndSettle();
    await tester.tap(find.text(label));
    await tester.pumpAndSettle();
  }

  testWidgets(
    'batch download reports partial success and retry skips already queued copies',
    (tester) async {
      final deps = await setup(tester);
      final fresh = _tracks[0].copyWith(
        id: '115:fresh',
        sourceType: MusicSourceType.cloud115,
      );
      final failed = _tracks[1].copyWith(
        id: '115:retry',
        sourceType: MusicSourceType.cloud115,
      );
      final complete = _tracks[2].copyWith(
        id: '115:complete',
        sourceType: MusicSourceType.cloud115,
      );
      final downloads = _DownloadQueue();
      downloads.records[failed.id] = OfflineDownload(
        id: 'failed-entry',
        accountId: 'fixture',
        track: failed,
        status: OfflineDownloadStatus.failed,
        filePath: 'unopened-fixture',
      );
      downloads.records[complete.id] = OfflineDownload(
        id: 'complete-entry',
        accountId: 'fixture',
        track: complete,
        status: OfflineDownloadStatus.completed,
        filePath: 'unopened-fixture',
      );
      downloads.failures.add(fresh.id);
      addTearDown(() => _drain(tester, downloads.close));
      var completed = 0;
      await tester.pumpWidget(
        host(
          TrackBatchBar(
            tracks: [fresh, failed, complete, _tracks.first],
            visibleCount: 4,
            library: deps.libraryController,
            playback: deps.playbackCoordinator,
            downloads: downloads,
            onSelectAll: () {},
            onClose: () {},
            onCompleted: () => completed++,
          ),
        ),
      );
      await chooseBatch(tester, '下载所选云端歌曲');
      expect(downloads.enqueued, ['115:fresh']);
      expect(downloads.retried, ['failed-entry']);
      expect(downloads.batchCalls, 1);
      expect(find.text('已加入 1 首，跳过 2 首，失败 1 首，请检查账号和存储后重试。'), findsOneWidget);
      expect(completed, 0);
      downloads.failures.clear();
      await chooseBatch(tester, '下载所选云端歌曲');
      expect(downloads.enqueued, ['115:fresh', '115:fresh']);
      expect(downloads.retried, ['failed-entry']);
      expect(downloads.batchCalls, 2);
      expect(completed, 1);
    },
  );

  testWidgets(
    'canceling batch playlist dialog keeps selection and unlocks search',
    (tester) async {
      final deps = await setup(tester);
      await tester.pumpWidget(host(favorites(deps)));
      await tester.tap(find.text('选择歌曲'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('全选当前结果'));
      await tester.pumpAndSettle();
      await chooseBatch(tester, '添加到歌单');
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(find.text('已选 3 首'), findsOneWidget);
      expect(
        tester
            .widget<TextField>(find.byKey(const ValueKey('favorites-search')))
            .enabled,
        isTrue,
      );
      expect(deps.libraryController.playlists, isEmpty);
    },
  );

  for (final connection in [
    OfflineConnectionState.initializing,
    OfflineConnectionState.unavailable,
    OfflineConnectionState.closed,
  ]) {
    testWidgets(
      'batch download stays disabled when owner is ${connection.name}',
      (tester) async {
        final deps = await setup(tester);
        final cloud = _tracks.first.copyWith(
          id: '115:disconnected',
          sourceType: MusicSourceType.cloud115,
        );
        final downloads = _DownloadQueue()..connection = connection;
        addTearDown(() => _drain(tester, downloads.close));
        await tester.pumpWidget(
          host(
            TrackBatchBar(
              tracks: [cloud],
              visibleCount: 1,
              library: deps.libraryController,
              playback: deps.playbackCoordinator,
              downloads: downloads,
              onSelectAll: () {},
              onClose: () {},
              onCompleted: () {},
            ),
          ),
        );
        await tester.tap(find.text('批量操作'));
        await tester.pumpAndSettle();
        final action = tester.widget<PopupMenuItem<String>>(
          find.ancestor(
            of: find.text('下载所选云端歌曲'),
            matching: find.byType(PopupMenuItem<String>),
          ),
        );
        expect(action.enabled, isFalse);
        await tester.tap(find.text('下载所选云端歌曲'));
        await tester.pumpAndSettle();
        expect(downloads.batchCalls, 0);
        expect(downloads.enqueued, isEmpty);
        expect(downloads.retried, isEmpty);
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets(
    'favorites independent search plays only matches and clears safely',
    (tester) async {
      final deps = await setup(tester);
      deps.libraryController.setSearchQuery('library-only query');
      await tester.pumpWidget(host(favorites(deps)));
      await tester.enterText(
        find.byKey(const ValueKey('favorites-search')),
        'wave ocean',
      );
      await tester.pumpAndSettle();
      expect(find.byType(TrackListTile), findsNWidgets(2));
      await tester.tap(find.text('播放搜索结果 (2)'));
      await tester.pumpAndSettle();
      expect(deps.playbackCoordinator.queue.map((track) => track.id).toSet(), {
        'local:a',
        'local:c',
      });
      await tester.enterText(
        find.byKey(const ValueKey('favorites-search')),
        'not present',
      );
      await tester.pumpAndSettle();
      expect(find.text('收藏中没有匹配的歌曲'), findsOneWidget);
      await tester.tap(find.text('清空搜索'));
      await tester.pumpAndSettle();
      expect(find.byType(TrackListTile), findsNWidgets(3));
      expect(deps.libraryController.searchQuery, 'library-only query');
    },
  );

  testWidgets(
    'favorite batch edit only affects current results and can be retried after empty',
    (tester) async {
      final deps = await setup(tester);
      await tester.pumpWidget(host(favorites(deps)));
      await tester.enterText(
        find.byKey(const ValueKey('favorites-search')),
        'wave',
      );
      await tester.pumpAndSettle();
      await tester.longPress(find.byType(TrackListTile).first);
      await tester.pumpAndSettle();
      expect(find.text('已选 1 首'), findsOneWidget);
      await tester.tap(find.text('全选当前结果'));
      await tester.pumpAndSettle();
      await chooseBatch(tester, '取消收藏所选');
      expect(deps.libraryController.favoriteIds, {'local:b'});
      await tester.tap(find.byTooltip('清空收藏搜索'));
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<TextField>(find.byKey(const ValueKey('favorites-search')))
            .enabled,
        isTrue,
      );
      await tester.tap(find.text('选择歌曲'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('全选当前结果'));
      await tester.pumpAndSettle();
      await chooseBatch(tester, '取消收藏所选');
      expect(find.text('还没有收藏的歌曲'), findsOneWidget);
      await _drain(
        tester,
        () => deps.libraryController.setFavorites(['local:a'], true),
      );
      expect(find.byType(TrackListTile), findsOneWidget);
      expect(
        tester
            .widget<TextField>(find.byKey(const ValueKey('favorites-search')))
            .enabled,
        isTrue,
      );
    },
  );

  testWidgets(
    'changing collection query clears hidden selection before queue batch',
    (tester) async {
      final deps = await setup(tester);
      await tester.pumpWidget(host(favorites(deps)));
      await tester.tap(find.text('选择歌曲'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('全选当前结果'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('favorites-search')),
        'Sky',
      );
      await tester.pumpAndSettle();
      expect(find.text('已选 0 首'), findsOneWidget);
      await tester.tap(find.text('全选当前结果'));
      await tester.pumpAndSettle();
      await chooseBatch(tester, '添加到播放队列');
      expect(deps.playbackCoordinator.queue.single.id, 'local:b');
    },
  );

  testWidgets(
    'playlist search preserves stored order and batch removal excludes hidden songs',
    (tester) async {
      final deps = await setup(tester);
      await _drain(tester, () async {
        await deps.libraryController.createPlaylistWithTracks('海边的歌单', [
          'local:c',
          'local:b',
          'local:a',
        ]);
      });
      await tester.pumpWidget(host(playlists(deps)));
      await tester.tap(find.text('海边的歌单'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('playlist-track-search')),
        'wave',
      );
      await tester.pumpAndSettle();
      expect(
        tester
            .widgetList<TrackListTile>(find.byType(TrackListTile))
            .map((tile) => tile.track.id),
        ['local:c', 'local:a'],
      );
      await tester.tap(find.text('播放结果'));
      await tester.pumpAndSettle();
      expect(deps.playbackCoordinator.queue.map((track) => track.id), [
        'local:c',
        'local:a',
      ]);
      await tester.tap(find.byTooltip('选择歌曲'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('全选当前结果'));
      await tester.pumpAndSettle();
      await chooseBatch(tester, '从此歌单移除所选');
      expect(deps.libraryController.playlists.single.trackIds, ['local:b']);
      expect(find.text('此歌单中没有匹配的歌曲'), findsOneWidget);
      await tester.tap(find.text('清空搜索'));
      await tester.pumpAndSettle();
      expect(find.text('清晨 Rain'), findsOneWidget);
    },
  );

  testWidgets(
    'batch playlist dialog adds in selected visible order without duplicates',
    (tester) async {
      final deps = await setup(tester);
      await _drain(tester, () async {
        await deps.libraryController.createPlaylistWithTracks('目标歌单', [
          'local:b',
        ]);
      });
      await tester.pumpWidget(host(favorites(deps)));
      await tester.tap(find.text('选择歌曲'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('全选当前结果'));
      await tester.pumpAndSettle();
      final ordered = tester
          .widgetList<TrackListTile>(find.byType(TrackListTile))
          .map((tile) => tile.track.id)
          .where((id) => id != 'local:b')
          .toList();
      await chooseBatch(tester, '添加到歌单');
      expect(find.text('添加 3 首歌曲到歌单'), findsOneWidget);
      await tester.tap(find.text('目标歌单'));
      await tester.pumpAndSettle();
      expect(deps.libraryController.playlists.single.trackIds, [
        'local:b',
        ...ordered,
      ]);
      expect(find.text('选择歌曲'), findsOneWidget);
    },
  );

  for (final width in [390.0, 1280.0]) {
    for (final light in [false, true]) {
      testWidgets('batch selection fits $width ${light ? 'light' : 'dark'}', (
        tester,
      ) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = Size(width, 844);
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });
        await fonts(tester);
        final deps = await setup(tester);
        final boundary = GlobalKey();
        await tester.pumpWidget(
          host(
            favorites(deps, compact: width < 880),
            light: light,
            boundary: boundary,
          ),
        );
        await tester.tap(find.text('选择歌曲'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('全选当前结果'));
        await tester.pumpAndSettle();
        expect(find.text('已选 3 首'), findsOneWidget);
        expect(tester.takeException(), isNull);
        await capture(
          tester,
          boundary,
          'favorites-batch-${width.toInt()}-${light ? 'light' : 'dark'}',
        );
        await tester.tap(find.text('批量操作'));
        await tester.pumpAndSettle();
        expect(find.text('取消收藏所选'), findsOneWidget);
        expect(tester.takeException(), isNull);
      });
    }
  }
}
