import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/app/app_dependencies.dart';
import 'package:tuneberth/app/app_theme.dart';
import 'package:tuneberth/features/library/domain/library_merge.dart';
import 'package:tuneberth/features/library/domain/music_playlist.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/library/presentation/favorites_page.dart';
import 'package:tuneberth/features/library/presentation/library_page.dart';
import 'package:tuneberth/features/library/presentation/playlists_page.dart';
import 'package:tuneberth/features/library/presentation/track_batch_bar.dart';
import 'package:tuneberth/features/offline/data/offline_download_manager.dart';
import 'package:tuneberth/features/offline/domain/offline_download.dart';
import 'package:tuneberth/features/offline/domain/offline_downloads.dart';
import 'package:tuneberth/shared/widgets/track_list_tile.dart';

const _tracks = [
  MusicTrack(
    id: '115:ocean',
    sourceId: '115',
    sourceType: MusicSourceType.cloud115,
    title: 'Ocean',
    artist: 'Wave',
    fileName: 'ocean.flac',
  ),
  MusicTrack(
    id: '115:rain',
    sourceId: '115',
    sourceType: MusicSourceType.cloud115,
    title: 'Rain',
    artist: 'Sky',
    fileName: 'rain.flac',
  ),
];

enum _Page { library, favorites, playlist }

class _GatedDownloads extends OfflineDownloadManager {
  _GatedDownloads()
    : super(
        directory: Directory('tmp/validation/unused-batch-lifecycle-fixture'),
        resolveSource: (_, _) async =>
            throw UnsupportedError('No network in this fixture'),
        accountId: () => 'fixture',
        sessionEpoch: () => 0,
      );

  final gates = <Completer<void>>[];

  // Admission is fully simulated; there is no manifest/runtime to initialize.
  @override
  OfflineConnectionState get connectionState =>
      super.connectionState == OfflineConnectionState.closed
      ? OfflineConnectionState.closed
      : OfflineConnectionState.ready;

  @override
  Future<OfflineEnqueueBatchResult> enqueueBatch(
    Iterable<MusicTrack> tracks,
  ) async {
    final count = tracks.length;
    final gate = Completer<void>();
    gates.add(gate);
    await gate.future;
    return OfflineEnqueueBatchResult(accepted: count, skipped: 0, failed: 0);
  }

  void releaseAll() {
    for (final gate in gates) {
      if (!gate.isCompleted) gate.complete();
    }
  }

  @override
  Future<void> close() async {
    releaseAll();
    await super.close();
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

Widget _host(_Page page, AppDependencies deps, _GatedDownloads downloads) {
  final content = switch (page) {
    _Page.library => LibraryPage(
      libraryController: deps.libraryController,
      playbackCoordinator: deps.playbackCoordinator,
      downloads: downloads,
      onManageSources: () {},
      compact: false,
    ),
    _Page.favorites => FavoritesPage(
      libraryController: deps.libraryController,
      playbackCoordinator: deps.playbackCoordinator,
      downloads: downloads,
      onBrowseLibrary: () {},
      compact: false,
    ),
    _Page.playlist => PlaylistsPage(
      libraryController: deps.libraryController,
      playbackCoordinator: deps.playbackCoordinator,
      downloads: downloads,
      onBrowseLibrary: () {},
      compact: false,
    ),
  };
  return MaterialApp(
    theme: AppTheme.dark,
    localizationsDelegates: GlobalMaterialLocalizations.delegates,
    supportedLocales: const [Locale('zh', 'CN')],
    locale: const Locale('zh', 'CN'),
    home: Scaffold(body: content),
  );
}

Finder _search(_Page page) => find.byKey(
  ValueKey(switch (page) {
    _Page.library => 'library-search-field',
    _Page.favorites => 'favorites-search',
    _Page.playlist => 'playlist-track-search',
  }),
);

Future<AppDependencies> _setup(
  WidgetTester tester,
  _Page page,
  _GatedDownloads downloads,
) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(1000, 900);
  final deps = AppDependencies.createInMemory();
  addTearDown(() async {
    await tester.pumpWidget(const SizedBox.shrink());
    downloads.releaseAll();
    await _drain(tester, downloads.close);
    await _drain(tester, deps.dispose);
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });
  deps.libraryController.seedTracksForTesting(_tracks);
  await _drain(tester, () async {
    await deps.libraryController.setFavorites(
      _tracks.map((track) => track.id),
      true,
    );
    await deps.libraryController.createPlaylistWithTracks('Lifecycle', [
      for (final track in _tracks) track.id,
    ]);
  });
  await tester.pumpWidget(_host(page, deps, downloads));
  await tester.pumpAndSettle();
  if (page == _Page.playlist) {
    await tester.tap(find.text('Lifecycle'));
    await tester.pumpAndSettle();
  }
  return deps;
}

Future<void> _startBatch(WidgetTester tester, _GatedDownloads downloads) async {
  await tester.longPress(find.byType(TrackListTile).first);
  await tester.pumpAndSettle();
  await tester.tap(find.text('全选当前结果'));
  await tester.pumpAndSettle();
  await tester.tap(find.text('批量操作'));
  await tester.pumpAndSettle();
  await tester.tap(find.text('下载所选云端歌曲'));
  // Admission is intentionally pending, so its progress spinner cannot settle.
  await tester.pump();
  expect(downloads.gates, hasLength(1));
}

void main() {
  for (final page in _Page.values) {
    testWidgets(
      '${page.name} clears orphaned busy state and ignores disposed batch completion',
      (tester) async {
        final downloads = _GatedDownloads();
        final deps = await _setup(tester, page, downloads);
        await _startBatch(tester, downloads);
        expect(tester.widget<TextField>(_search(page)).enabled, isFalse);

        // A scan removes every projected row while disk admission is pending.
        deps.libraryController.seedTracksForTesting(const []);
        await tester.pumpAndSettle();
        expect(find.byType(TrackBatchBar), findsNothing);
        deps.libraryController.seedTracksForTesting(_tracks);
        await tester.pumpAndSettle();
        expect(tester.widget<TextField>(_search(page)).enabled, isTrue);

        await tester.enterText(_search(page), 'Ocean');
        await tester.pumpAndSettle();
        expect(find.byType(TrackListTile), findsOneWidget);
        await tester.longPress(find.byType(TrackListTile));
        await tester.pumpAndSettle();
        expect(find.text('已选 1 首'), findsOneWidget);

        // Completion belongs to the disposed bar, not this new selection.
        downloads.releaseAll();
        await tester.pumpAndSettle();
        expect(find.text('已选 1 首'), findsOneWidget);
        expect(tester.widget<TextField>(_search(page)).enabled, isTrue);
        expect(find.textContaining('已加入 2 首'), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );
  }

  for (final filter in ['query', 'source']) {
    testWidgets(
      'library empty $filter keeps its mounted batch busy until admission ends',
      (tester) async {
        final downloads = _GatedDownloads();
        final deps = await _setup(tester, _Page.library, downloads);
        await _startBatch(tester, downloads);
        if (filter == 'query') {
          deps.libraryController.setSearchQuery('missing');
        } else {
          deps.libraryController.setSourceFilter(LibrarySourceFilter.local);
        }
        await tester.pump();
        expect(find.byType(TrackBatchBar), findsOneWidget);
        expect(
          tester.widget<TextField>(_search(_Page.library)).enabled,
          isFalse,
        );

        downloads.releaseAll();
        await tester.pumpAndSettle();
        expect(find.byType(TrackBatchBar), findsNothing);
        expect(
          tester.widget<TextField>(_search(_Page.library)).enabled,
          isTrue,
        );
        deps.libraryController.setSearchQuery('');
        deps.libraryController.setSourceFilter(LibrarySourceFilter.all);
        await tester.pumpAndSettle();
        await tester.longPress(find.byType(TrackListTile).first);
        await tester.pumpAndSettle();
        expect(find.text('已选 1 首'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );
  }

  test('empty playlist evicts its old projection', () async {
    final deps = AppDependencies.createInMemory();
    addTearDown(deps.dispose);
    final library = deps.libraryController;
    library.seedTracksForTesting(_tracks);
    await library.createPlaylistWithTracks('Projection', [_tracks.first.id]);
    final playlist = library.playlists.single;
    final before = library.tracksForPlaylist(playlist);
    final empty = MusicPlaylist(
      id: playlist.id,
      name: playlist.name,
      trackIds: const [],
      createdAt: playlist.createdAt,
      updatedAt: playlist.updatedAt,
    );
    expect(library.tracksForPlaylist(empty), isEmpty);
    expect(identical(before, library.tracksForPlaylist(playlist)), isFalse);
    library.seedTracksForTesting([
      _tracks.first.copyWith(title: 'Updated'),
      _tracks.last,
    ]);
    expect(library.tracksForPlaylist(empty), isEmpty);
    expect(library.tracksForPlaylist(playlist).single.title, 'Updated');
  });
}
