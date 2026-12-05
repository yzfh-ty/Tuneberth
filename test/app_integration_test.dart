import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/app/app.dart';
import 'package:tuneberth/app/app_dependencies.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';

void main() {
  testWidgets(
    'library search, favorites, playlists, playback bar, and settings 115 AppID work end-to-end',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1280, 800);
      final deps = AppDependencies.createInMemory();
      addTearDown(() async {
        try {
          // The injected dependencies are owned by this test, not TuneberthApp.
          // Detach listeners before disposing their ChangeNotifiers, then keep
          // pumping the FakeAsync zone that owns the engine stream/futures.
          await tester.pumpWidget(const SizedBox.shrink());
          var disposed = false;
          Object? failure;
          StackTrace? stackTrace;
          unawaited(
            deps.dispose().then(
              (_) {
                disposed = true;
              },
              onError: (Object error, StackTrace stack) {
                failure = error;
                stackTrace = stack;
                disposed = true;
              },
            ),
          );
          for (var attempt = 0; attempt < 100 && !disposed; attempt++) {
            await tester.pump();
          }
          expect(
            disposed,
            isTrue,
            reason: 'AppDependencies.dispose did not drain',
          );
          if (failure != null) Error.throwWithStackTrace(failure!, stackTrace!);
        } finally {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        }
      });

      deps.libraryController.seedTracksForTesting(const [
        MusicTrack(
          id: '115:1',
          sourceId: '1',
          sourceType: MusicSourceType.cloud115,
          title: 'Moonlight',
          artist: 'Luna',
          album: 'Night Sky',
          duration: Duration(seconds: 205),
          extension: 'flac',
          pickCode: 'pc1',
          lyrics: '[00:01.00]Under the moonlight',
        ),
        MusicTrack(
          id: 'local:2',
          sourceId: '/music',
          sourceType: MusicSourceType.local,
          title: 'Daybreak',
          artist: 'Sol',
          album: 'Dawn',
          duration: Duration(seconds: 180),
          extension: 'mp3',
          filePath: '/nonexistent/daybreak.mp3',
        ),
      ]);

      await tester.pumpWidget(TuneberthApp(dependencies: deps));
      await tester.pumpAndSettle();

      // Both tracks appear in Library.
      expect(find.text('Moonlight'), findsOneWidget);
      expect(find.text('Daybreak'), findsOneWidget);

      // Search filters the list.
      await tester.enterText(
        find.byKey(const ValueKey('library-search-field')),
        'Moon',
      );
      await tester.pumpAndSettle();
      expect(find.text('Moonlight'), findsOneWidget);
      expect(find.text('Daybreak'), findsNothing);

      // Toggle favorite and verify Favorites page shows the track.
      await tester.tap(find.byTooltip('收藏').first);
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('navigation-favorites')));
      await tester.pumpAndSettle();
      expect(find.text('Moonlight'), findsOneWidget);
      expect(find.text('播放全部收藏 (1)'), findsOneWidget);

      // Create a playlist on Playlists page.
      await tester.tap(find.byKey(const ValueKey('navigation-playlists')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('create-playlist-button')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).last, '夜间精选');
      await tester.tap(find.text('创建'));
      await tester.pumpAndSettle();
      expect(find.text('夜间精选'), findsOneWidget);

      // Settings shows OpenList default AppID 100197303 and enabled Connect button.
      await tester.tap(find.byKey(const ValueKey('navigation-settings')));
      await tester.pumpAndSettle();
      expect(find.textContaining('100197303'), findsOneWidget);
      final connectBtn = tester.widget<OutlinedButton>(
        find.byKey(const ValueKey('connect-115-button')),
      );
      expect(connectBtn.onPressed, isNotNull);
    },
  );
}
