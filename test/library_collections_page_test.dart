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
import 'package:tuneberth/app/app_dependencies.dart';
import 'package:tuneberth/app/app_theme.dart';
import 'package:tuneberth/features/library/domain/library_collections.dart';
import 'package:tuneberth/features/library/domain/library_merge.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/library/presentation/library_collections_view.dart';
import 'package:tuneberth/features/library/presentation/library_page.dart';
import 'package:tuneberth/features/library/presentation/track_batch_bar.dart';
import 'package:tuneberth/features/offline/data/offline_download_manager.dart';
import 'package:tuneberth/features/playback/domain/playback_source.dart';

MusicTrack _track(
  String id,
  String title, {
  String artist = '澄海',
  String album = '远行',
  String albumArtist = '',
  int disc = 1,
  int number = 1,
  Duration? duration = const Duration(minutes: 3, seconds: 12),
  bool cloud = false,
  String? filePath,
}) => MusicTrack(
  id: id,
  sourceId: id,
  sourceType: cloud ? MusicSourceType.cloud115 : MusicSourceType.local,
  title: title,
  artist: artist,
  album: album,
  albumArtist: albumArtist,
  discNumber: disc,
  trackNumber: number,
  duration: duration,
  fileName: '$title.flac',
  extension: 'flac',
  filePath: filePath ?? 'content://music.test/document/$id',
  fileSize: 4,
);

final _discOneFirst = _track('local:disc1-1', '启程', number: 1);
final _discOneSecond = _track('local:disc1-2', '夜航', number: 2);
final _discTwoFirst = _track('local:disc2-1', '归途', disc: 2, number: 1);
final _discTwoLast = _track('local:disc2-tail', '尾声', disc: 2, number: 0);
final _otherOwner = _track('local:same-title', '林间的远行', artist: '林间');
final _compilationLead = _track(
  'local:compilation-lead',
  '长夜序曲',
  artist: '主唱',
  albumArtist: '群星',
  album: '群星夜',
  number: 1,
);
final _compilationGuest = _track(
  'local:compilation-guest',
  '客座的回声',
  artist: '客座歌手',
  albumArtist: '群星',
  album: '群星夜',
  number: 2,
);
final _unknown = _track(
  'local:unknown',
  '尚未整理的录音',
  artist: '',
  album: '',
  duration: null,
  filePath: r'C:\Music\未分类\unknown.flac',
);
final _cloud = _track(
  '115:cloud-letter',
  '云端海风',
  artist: '云端歌手',
  album: '云端来信',
  cloud: true,
);
final _tracks = [
  _discTwoLast,
  _compilationGuest,
  _otherOwner,
  _discOneSecond,
  _unknown,
  _discTwoFirst,
  _cloud,
  _compilationLead,
  _discOneFirst,
];
final _albumOrder = [
  _discOneFirst.id,
  _discOneSecond.id,
  _discTwoFirst.id,
  _discTwoLast.id,
];

Future<void> _pumpUntil(WidgetTester tester, bool Function() predicate) async {
  for (var attempt = 0; attempt < 300 && !predicate(); attempt++) {
    await tester.pump(const Duration(milliseconds: 16));
    if (!predicate()) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 1)),
      );
    }
  }
  expect(predicate(), isTrue, reason: 'collection UI action did not finish');
  await tester.pump();
}

Future<void> _drainAction(
  WidgetTester tester,
  Future<void> Function() action,
) async {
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
  await _pumpUntil(tester, () => done);
  if (failure != null) Error.throwWithStackTrace(failure!, trace!);
}

void main() {
  late AppDependencies deps;
  var captureFontLoaded = false;
  var viewSize = const Size(390, 844);

  Future<void> initialize(
    WidgetTester tester, {
    Size size = const Size(390, 844),
    OfflineDownloadManager? downloads,
  }) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
    viewSize = size;
    deps = AppDependencies.createInMemory(offlineDownloads: downloads);
    deps.libraryController.seedTracksForTesting(_tracks);
    addTearDown(() async {
      try {
        await tester.pumpWidget(const SizedBox.shrink());
        await _drainAction(tester, deps.dispose);
      } finally {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      }
    });
  }

  Widget host({bool light = false, GlobalKey? boundary}) {
    final baseTheme = light ? AppTheme.light : AppTheme.dark;
    final theme = captureFontLoaded
        ? baseTheme.copyWith(
            textTheme: baseTheme.textTheme.apply(fontFamily: 'Microsoft YaHei'),
          )
        : baseTheme;
    return RepaintBoundary(
      key: boundary,
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: theme,
        localizationsDelegates: GlobalMaterialLocalizations.delegates,
        supportedLocales: const [Locale('zh', 'CN')],
        locale: const Locale('zh', 'CN'),
        home: Scaffold(
          body: LibraryPage(
            libraryController: deps.libraryController,
            playbackCoordinator: deps.playbackCoordinator,
            onManageSources: () {},
            compact: viewSize.width < AppTheme.compactBreakpoint,
            downloads: deps.offlineDownloads,
          ),
        ),
      ),
    );
  }

  // Reassigned for each test so collection snapshot identity can be inspected
  // without adding a debug-only surface to the library page.
  late LibraryCollectionsView Function() testerCollections;

  LibraryCollections getCollections() => testerCollections().collections;

  Future<void> pumpLibrary(WidgetTester tester, {bool light = false}) async {
    testerCollections = () => tester.widget<LibraryCollectionsView>(
      find.byType(LibraryCollectionsView),
    );
    await tester.pumpWidget(host(light: light));
    await tester.pumpAndSettle();
  }

  Future<void> mode(WidgetTester tester, String label) async {
    await tester.ensureVisible(
      find.byKey(const ValueKey('library-browse-modes'), skipOffstage: false),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.descendant(
        of: find.byKey(const ValueKey('library-browse-modes')),
        matching: find.text(label),
      ),
    );
    await tester.pumpAndSettle();
  }

  AlbumCollection album(String title, {String? artist}) =>
      getCollections().albums.firstWhere(
        (album) =>
            album.title == title &&
            (artist == null || album.artistName == artist),
      );

  Future<void> openAlbum(WidgetTester tester, AlbumCollection album) async {
    final tile = find.byKey(ValueKey('album-${album.id}'));
    await tester.ensureVisible(tile);
    await tester.tap(tile);
    await tester.pumpAndSettle();
  }

  Future<void> openArtist(WidgetTester tester, String name) async {
    final artist = getCollections().artists.firstWhere(
      (item) => item.name == name,
    );
    final tile = find.byKey(ValueKey('artist-${artist.id}'));
    await tester.ensureVisible(tile);
    await tester.tap(tile);
    await tester.pumpAndSettle();
  }

  Future<void> capture(
    WidgetTester tester,
    GlobalKey boundary,
    String name,
  ) async {
    final destination = Platform.environment['TUNEBERTH_CAPTURE_DIR'];
    if (destination == null) return;
    await tester.pump(const Duration(milliseconds: 200));
    final render =
        boundary.currentContext!.findRenderObject() as RenderRepaintBoundary;
    await tester.runAsync(() async {
      final image = await render.toImage(pixelRatio: 1);
      try {
        final data = await image.toByteData(format: ui.ImageByteFormat.png);
        await Directory(destination).create(recursive: true);
        await File('$destination/collections-$name.png')
            .writeAsBytes(data!.buffer.asUint8List());
      } finally {
        image.dispose();
      }
    });
  }

  Future<void> loadCaptureFonts(WidgetTester tester) async {
    if (captureFontLoaded ||
        Platform.environment['TUNEBERTH_CAPTURE_DIR'] == null) {
      return;
    }
    await tester.runAsync(() async {
      final icons = FontLoader('MaterialIcons')
        ..addFont(rootBundle.load('fonts/MaterialIcons-Regular.otf'));
      await icons.load();
      final font = File('C:/Windows/Fonts/msyh.ttc');
      if (await font.exists()) {
        final loader = FontLoader('Microsoft YaHei')
          ..addFont(
            Future.value(ByteData.sublistView(await font.readAsBytes())),
          );
        await loader.load();
        captureFontLoaded = true;
      }
    });
  }

  testWidgets(
    'album search keeps the whole double-disc album and plays its order',
    (tester) async {
      await initialize(tester);
      await pumpLibrary(tester);
      expect(find.byTooltip('排序方式'), findsOneWidget);
      await mode(tester, '专辑');
      final target = album('远行', artist: '澄海');
      await tester.enterText(
        find.byKey(const ValueKey('library-search-field')),
        '夜航',
      );
      await tester.pumpAndSettle();
      expect(find.byKey(ValueKey('album-${target.id}')), findsOneWidget);
      expect(find.text('林间'), findsNothing);
      await openAlbum(tester, target);
      for (final id in _albumOrder) {
        expect(find.byKey(ValueKey('library-track-$id')), findsOneWidget);
      }
      expect(find.text('碟 1'), findsOneWidget);
      expect(find.text('碟 2'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('collection-play-all')));
      await _pumpUntil(tester, () => deps.playbackCoordinator.isPlaying);
      expect(
        deps.playbackCoordinator.queue.map((track) => track.id),
        _albumOrder,
      );
      final selected = find.byKey(
        ValueKey('library-track-${_discOneSecond.id}'),
      );
      await tester.tap(selected);
      await _pumpUntil(
        tester,
        () =>
            deps.playbackCoordinator.queueIndex == 1 &&
            deps.playbackCoordinator.isPlaying,
      );
      expect(
        deps.playbackCoordinator.queue.map((track) => track.id),
        _albumOrder,
      );
      await _drainAction(tester, deps.playbackCoordinator.clearQueue);
      await tester.tap(find.byKey(const ValueKey('collection-queue-all')));
      await tester.pumpAndSettle();
      expect(
        deps.playbackCoordinator.queue.map((track) => track.id),
        _albumOrder,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'song query source and sort persist when returning from collection browsing',
    (tester) async {
      await initialize(tester);
      await pumpLibrary(tester);
      await tester.enterText(
        find.byKey(const ValueKey('library-search-field')),
        '远行',
      );
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(ChoiceChip, '本地'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('排序方式'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('按艺术家'));
      await tester.pumpAndSettle();
      final expected = LibraryMerge.merge(
        _tracks,
        keyword: '远行',
        sourceFilter: LibrarySourceFilter.local,
        sortOrder: LibrarySortOrder.artist,
      ).tracks.map((track) => track.id).toList();
      await tester.tap(find.text('播放全部 (${expected.length})'));
      await _pumpUntil(tester, () => deps.playbackCoordinator.isPlaying);
      expect(deps.playbackCoordinator.queue.map((track) => track.id), expected);
      await mode(tester, '专辑');
      await mode(tester, '歌曲');
      expect(deps.libraryController.searchQuery, '远行');
      expect(deps.libraryController.sourceFilter, LibrarySourceFilter.local);
      expect(deps.libraryController.sortOrder, LibrarySortOrder.artist);
      expect(find.text('按艺术家'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'guest artist plays only their songs but opens the complete compilation',
    (tester) async {
      await initialize(tester);
      await pumpLibrary(tester);
      await mode(tester, '艺术家');
      await tester.enterText(
        find.byKey(const ValueKey('library-search-field')),
        '客座的回声',
      );
      await tester.pumpAndSettle();
      await openArtist(tester, '客座歌手');
      await tester.tap(find.byKey(const ValueKey('collection-play-all')));
      await _pumpUntil(tester, () => deps.playbackCoordinator.isPlaying);
      expect(deps.playbackCoordinator.queue.map((track) => track.id), [
        _compilationGuest.id,
      ]);
      final compilation = album('群星夜');
      await openAlbum(tester, compilation);
      expect(
        find.byKey(ValueKey('library-track-${_compilationLead.id}')),
        findsOneWidget,
      );
      expect(
        find.byKey(ValueKey('library-track-${_compilationGuest.id}')),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const ValueKey('collection-play-all')));
      await _pumpUntil(
        tester,
        () =>
            deps.playbackCoordinator.queue.length == 2 &&
            deps.playbackCoordinator.isPlaying,
      );
      expect(deps.playbackCoordinator.queue.map((track) => track.id), [
        _compilationLead.id,
        _compilationGuest.id,
      ]);
      await tester.tap(find.byKey(const ValueKey('collection-back')));
      await tester.pumpAndSettle();
      expect(find.text('专辑作品'), findsOneWidget);
      expect(find.text('播放艺术家'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('collection-back')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('library-artists-grid')),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'album track actions reuse favorites playlists and next-up behavior',
    (tester) async {
      await initialize(tester);
      await _drainAction(tester, () async {
        await deps.libraryController.createPlaylist('路上的声音');
      });
      await pumpLibrary(tester);
      await mode(tester, '专辑');
      await openAlbum(tester, album('远行', artist: '澄海'));
      final tile = find.byKey(ValueKey('library-track-${_discOneFirst.id}'));
      await tester.tap(
        find.descendant(of: tile, matching: find.byTooltip('收藏')),
      );
      await tester.pumpAndSettle();
      expect(deps.libraryController.isFavorite(_discOneFirst.id), isTrue);
      await tester.tap(
        find.descendant(of: tile, matching: find.byTooltip('更多操作')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('添加到歌单'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('路上的声音'));
      await tester.pumpAndSettle();
      expect(deps.libraryController.playlists.single.trackIds, [
        _discOneFirst.id,
      ]);
      await tester.tap(
        find.descendant(of: tile, matching: find.byTooltip('更多操作')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('下一首播放'));
      await tester.pumpAndSettle();
      expect(deps.playbackCoordinator.queue.map((track) => track.id), [
        _discOneFirst.id,
      ]);
    },
  );

  testWidgets('album cloud track menu starts an offline download', (
    tester,
  ) async {
    late Directory directory;
    await tester.runAsync(() async {
      directory = await Directory.systemTemp.createTemp(
        'tuneberth-collections-ui-',
      );
    });
    final downloads = OfflineDownloadManager(
      directory: directory,
      accountId: () => 'collection-ui-account',
      sessionEpoch: () => 0,
      resolveSource: (track, _) async => PlaybackSource(
        trackId: track.id,
        uri: Uri.https('offline.invalid', '/${track.id}'),
      ),
      clientFactory: () => MockClient.streaming(
        (request, _) async => http.StreamedResponse(
          Stream.value([1, 2, 3, 4]),
          200,
          contentLength: 4,
          headers: {'content-type': 'audio/flac'},
        ),
      ),
    );
    await initialize(tester, downloads: downloads);
    addTearDown(() async {
      await _drainAction(tester, downloads.close);
      await tester.runAsync(() => directory.delete(recursive: true));
    });
    await _drainAction(tester, downloads.initialize);
    await pumpLibrary(tester);
    await mode(tester, '专辑');
    await openAlbum(tester, album('云端来信'));
    final tile = find.byKey(ValueKey('library-track-${_cloud.id}'));
    await tester.tap(
      find.descendant(of: tile, matching: find.byTooltip('更多操作')),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('下载到本机'));
    await _pumpUntil(
      tester,
      () => find.text('已加入离线下载，可在“离线”中查看进度。').evaluate().isNotEmpty,
    );
    await _drainAction(tester, downloads.waitForIdle);
    expect(
      downloads.entries.single.isComplete,
      isTrue,
      reason:
          '${downloads.entries.single.status}: ${downloads.entries.single.errorMessage}',
    );
    expect(find.text('已加入离线下载，可在“离线”中查看进度。'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'song batch selection reconciles filters and reuses queue favorite playlist actions',
    (tester) async {
      await initialize(tester);
      await _drainAction(tester, () async {
        await deps.libraryController.createPlaylist('批量旅途');
      });
      deps.libraryController.setSearchQuery('远行');
      await pumpLibrary(tester);
      final first = find.byKey(ValueKey('library-track-${_discOneFirst.id}'));
      final second = find.byKey(ValueKey('library-track-${_discOneSecond.id}'));
      await tester.longPress(first);
      await tester.pumpAndSettle();
      expect(find.text('已选 1 首'), findsOneWidget);
      await tester.tap(second);
      await tester.pumpAndSettle();
      expect(find.text('已选 2 首'), findsOneWidget);
      expect(deps.playbackCoordinator.queue, isEmpty);
      await tester.enterText(
        find.byKey(const ValueKey('library-search-field')),
        '夜航',
      );
      await tester.pumpAndSettle();
      expect(find.text('已选 1 首'), findsOneWidget);
      await tester.tap(find.text('115 网盘'));
      await tester.pumpAndSettle();
      expect(find.text('已选 0 首'), findsOneWidget);
      await tester.tap(find.text('清空筛选'));
      await tester.pumpAndSettle();
      final expected = deps.libraryController.tracks
          .map((track) => track.id)
          .toList();
      await tester.tap(find.text('全选当前结果'));
      await tester.pumpAndSettle();
      expect(find.text('已选 9 首'), findsOneWidget);
      await tester.tap(find.byTooltip('批量操作'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('添加到播放队列'));
      await tester.pumpAndSettle();
      expect(deps.playbackCoordinator.queue.map((track) => track.id), expected);
      expect(find.byType(TrackBatchBar), findsNothing);
      expect(
        find.byKey(const ValueKey('library-select-tracks')),
        findsOneWidget,
      );
      await tester.enterText(
        find.byKey(const ValueKey('library-search-field')),
        '夜航',
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('library-select-tracks')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('全选当前结果'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('批量操作'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('收藏所选'));
      await tester.pumpAndSettle();
      expect(deps.libraryController.isFavorite(_discOneSecond.id), isTrue);
      expect(find.byType(TrackBatchBar), findsNothing);
      await tester.tap(find.byKey(const ValueKey('library-select-tracks')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('全选当前结果'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('批量操作'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('添加到歌单'));
      await tester.pump(const Duration(milliseconds: 200));
      await tester.tap(find.text('批量旅途'));
      await _pumpUntil(
        tester,
        () => deps.libraryController.playlists.single.trackIds.contains(
          _discOneSecond.id,
        ),
      );
      await tester.pumpAndSettle();
      expect(deps.libraryController.playlists.single.trackIds, [
        _discOneSecond.id,
      ]);
      expect(find.byType(TrackBatchBar), findsNothing);
      await tester.tap(find.byKey(const ValueKey('library-select-tracks')));
      await tester.pumpAndSettle();
      await mode(tester, '专辑');
      expect(find.byType(TrackBatchBar), findsNothing);
      await openAlbum(tester, album('远行', artist: '澄海'));
      expect(find.byType(Checkbox), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'collections cache survives progress and query but refreshes on revision and source',
    (tester) async {
      await initialize(tester);
      await pumpLibrary(tester);
      await mode(tester, '专辑');
      final original = getCollections();
      deps.libraryController.setSearchQuery('夜航');
      await tester.pumpAndSettle();
      expect(identical(getCollections(), original), isTrue);
      await _drainAction(tester, () => deps.playbackCoordinator.setVolume(0.4));
      expect(identical(getCollections(), original), isTrue);
      await openAlbum(tester, album('远行', artist: '澄海'));
      deps.libraryController.seedTracksForTesting([
        _discOneFirst.copyWith(title: '启程（已更新）'),
        ..._tracks.where((track) => track.id != _discOneFirst.id),
      ]);
      await tester.pumpAndSettle();
      expect(identical(getCollections(), original), isFalse);
      expect(find.text('启程（已更新）'), findsOneWidget);
      deps.libraryController.setSourceFilter(LibrarySourceFilter.cloud115);
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('collection-detail-title')),
        findsNothing,
      );
      expect(getCollections().albums.single.title, '云端来信');
      expect(find.text('没有匹配的专辑'), findsOneWidget);
      deps.libraryController.setSearchQuery('');
      await tester.pumpAndSettle();
      await openAlbum(tester, album('云端来信'));
      deps.libraryController.seedTracksForTesting([_discOneFirst]);
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('collection-detail-title')),
        findsNothing,
      );
      expect(find.text('没有匹配的专辑'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'same album names and unknown metadata stay distinguishable and clear filters',
    (tester) async {
      await initialize(tester);
      await pumpLibrary(tester);
      await mode(tester, '专辑');
      expect(
        getCollections().albums.where((item) => item.title == '远行'),
        hasLength(2),
      );
      final unknown = getCollections().albums.firstWhere(
        (item) => item.isUnknownAlbum,
      );
      final tile = find.byKey(ValueKey('album-${unknown.id}'));
      await tester.ensureVisible(tile);
      expect(find.text('未知专辑 · 未分类'), findsOneWidget);
      expect(find.text('未知艺术家'), findsOneWidget);
      expect(find.textContaining('时长未知'), findsOneWidget);
      await tester.enterText(
        find.byKey(const ValueKey('library-search-field')),
        '完全没有结果的关键词',
      );
      await tester.pumpAndSettle();
      expect(find.text('没有匹配的专辑'), findsOneWidget);
      await tester.tap(find.text('清空筛选'));
      await tester.pumpAndSettle();
      expect(deps.libraryController.searchQuery, isEmpty);
      expect(find.byKey(const ValueKey('library-albums-grid')), findsOneWidget);
      await mode(tester, '歌曲');
      expect(find.byTooltip('排序方式'), findsOneWidget);
      expect(find.textContaining('播放全部 ('), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  for (final configuration in [
    (size: const Size(390, 844), light: false),
    (size: const Size(1280, 800), light: false),
    (size: const Size(390, 844), light: true),
    (size: const Size(1280, 800), light: true),
  ]) {
    final size = configuration.size;
    final light = configuration.light;
    testWidgets(
      'collection pages fit ${size.width} ${light ? 'light' : 'dark'}',
      (tester) async {
        await initialize(tester, size: size);
        await loadCaptureFonts(tester);
        final boundary = GlobalKey();
        testerCollections = () => tester.widget<LibraryCollectionsView>(
          find.byType(LibraryCollectionsView),
        );
        await tester.pumpWidget(host(light: light, boundary: boundary));
        await tester.pumpAndSettle();
        final suffix = '${size.width.toInt()}-${light ? 'light' : 'dark'}';
        await tester.tap(find.byKey(const ValueKey('library-select-tracks')));
        await tester.pumpAndSettle();
        await tester.tap(find.text('全选当前结果'));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        await capture(tester, boundary, 'song-selection-$suffix');
        await tester.tap(find.byTooltip('退出选择'));
        await tester.pumpAndSettle();
        await mode(tester, '专辑');
        expect(tester.takeException(), isNull);
        final segment = tester.getRect(
          find.byKey(const ValueKey('library-browse-modes')),
        );
        expect(segment.right, lessThanOrEqualTo(size.width));
        final grid = tester.widget<GridView>(
          find.byKey(const ValueKey('library-albums-grid')),
        );
        expect(grid.scrollDirection, Axis.vertical);
        await capture(tester, boundary, 'albums-$suffix');
        await openAlbum(tester, album('远行', artist: '澄海'));
        expect(tester.takeException(), isNull);
        final actions = tester.getRect(
          find.byKey(const ValueKey('collection-queue-all')),
        );
        expect(actions.right, lessThanOrEqualTo(size.width));
        expect(actions.bottom, lessThan(size.height));
        await capture(tester, boundary, 'album-detail-$suffix');
        await mode(tester, '艺术家');
        await openArtist(tester, '客座歌手');
        expect(tester.takeException(), isNull);
        expect(find.text('专辑作品'), findsOneWidget);
        await capture(tester, boundary, 'artist-detail-$suffix');
        expect(tester.takeException(), isNull);
      },
    );
  }
}
