import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/app/app_dependencies.dart';
import 'package:tuneberth/app/app_theme.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/library/presentation/playlists_page.dart';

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
  for (final size in [const Size(375, 812), const Size(1280, 800)]) {
    testWidgets('playlist import entry and ordering fit ${size.width}', (
      tester,
    ) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = size;
      final deps = AppDependencies.createInMemory();
      addTearDown(() async {
        try {
          await tester.pumpWidget(const SizedBox.shrink());
          await _pumpAction(
            tester,
            deps.dispose,
            description: 'playlist dependency disposal',
          );
        } finally {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        }
      });
      const tracks = [
        MusicTrack(
          id: 'local:a',
          sourceId: '/music',
          sourceType: MusicSourceType.local,
          title: 'A long playlist song title',
          artist: 'Artist one',
        ),
        MusicTrack(
          id: 'local:b',
          sourceId: '/music',
          sourceType: MusicSourceType.local,
          title: 'Second song',
          artist: 'Artist two',
        ),
      ];
      deps.libraryController.seedTracksForTesting(tracks);
      await _pumpAction(tester, () async {
        await deps.libraryController.createPlaylistWithTracks(
          'A long playlist name for narrow screens',
          tracks.map((track) => track.id).toList(),
        );
      }, description: 'playlist initialization');
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark,
          home: Scaffold(
            body: PlaylistsPage(
              libraryController: deps.libraryController,
              playbackCoordinator: deps.playbackCoordinator,
              onBrowseLibrary: () {},
              compact: size.width < 880,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('import-m3u-button')), findsOneWidget);
      await tester.tap(find.text('A long playlist name for narrow screens'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('playlist-detail-menu')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('调整歌曲顺序'));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('playlist-reorder-list')),
        findsOneWidget,
      );
      await tester.tap(find.byTooltip('移动歌曲').first);
      await tester.pumpAndSettle();
      await tester.tap(find.text('下移'));
      await tester.pumpAndSettle();
      expect(deps.libraryController.playlists.single.trackIds, [
        'local:b',
        'local:a',
      ]);
      expect(tester.takeException(), isNull);
    });
  }
}
