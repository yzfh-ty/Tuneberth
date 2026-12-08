import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/app/app_dependencies.dart';
import 'package:tuneberth/app/app_theme.dart';
import 'package:tuneberth/core/auth/cloud115_account.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/library/domain/track_metadata_override.dart';
import 'package:tuneberth/features/library/presentation/favorites_page.dart';
import 'package:tuneberth/features/library/presentation/library_controller.dart';
import 'package:tuneberth/features/library/presentation/library_page.dart';
import 'package:tuneberth/features/library/presentation/playlists_page.dart';
import 'package:tuneberth/features/library/presentation/track_metadata_editor.dart';
import 'package:tuneberth/shared/widgets/track_list_tile.dart';

const _sha1 = '1111111111111111111111111111111111111111';
const _track = MusicTrack(
  id: 'local:metadata-editor',
  sourceId: '/fixture',
  sourceType: MusicSourceType.local,
  title: '源标题',
  artist: '源艺术家',
  album: '源专辑',
  year: 2024,
  trackNumber: 3,
  discNumber: 1,
  fileSize: 123,
  sha1: _sha1,
  filePath: '/fixture/song.flac',
  fileName: 'song.flac',
);

class _EditingLibrary extends LibraryController {
  _EditingLibrary(Cloud115Account auth, {this.source = _track})
    : super(authSession: auth) {
    seedTracksForTesting([source]);
  }

  MusicTrack source;
  final stored = <String, TrackMetadataOverride>{};
  final calls =
      <(MusicTrack, TrackMetadataOverride?, TrackMetadataOverride?)>[];
  Completer<void>? gate;
  bool failSave = false;

  @override
  Map<String, TrackMetadataOverride> get metadataOverrides =>
      Map.unmodifiable(stored);

  @override
  MusicTrack? sourceTrackForId(String id) => id == source.id ? source : null;

  @override
  MusicTrack effectiveTrack(MusicTrack track) =>
      stored[track.id]?.apply(track) ?? track;

  @override
  bool canEditMetadata(MusicTrack track) =>
      !track.isTemporary && track.sha1 == _sha1 && track.fileSize > 0;

  @override
  Future<void> saveMetadataOverride(
    MusicTrack expectedSource,
    TrackMetadataOverride? expectedOverride,
    TrackMetadataOverride? value,
  ) async {
    value?.validate();
    calls.add((expectedSource, expectedOverride, value));
    await gate?.future;
    if (failSave) throw StateError('private/source?credential=secret');
    if (value == null) {
      stored.remove(source.id);
    } else {
      stored[source.id] = value;
    }
    notifyListeners();
  }
}

Future<void> _drain(WidgetTester tester, Future<void> operation) async {
  var done = false;
  Object? failure;
  unawaited(
    operation.then(
      (_) => done = true,
      onError: (Object error) {
        failure = error;
        done = true;
      },
    ),
  );
  for (var i = 0; i < 300 && !done; i++) {
    await tester.pump();
  }
  expect(done, isTrue);
  if (failure != null) throw failure!;
}

void main() {
  late AppDependencies deps;
  late _EditingLibrary library;

  Future<void> initialize(
    WidgetTester tester, {
    MusicTrack source = _track,
  }) async {
    deps = AppDependencies.createInMemory();
    library = _EditingLibrary(deps.authSession, source: source);
    addTearDown(() async {
      if (library.gate != null && !library.gate!.isCompleted) {
        library.gate!.complete();
      }
      await tester.pumpWidget(const SizedBox.shrink());
      await _drain(tester, library.close());
      await _drain(tester, deps.dispose());
    });
  }

  Widget host({
    Widget? page,
    bool light = false,
    double textScale = 1,
    double keyboardInset = 0,
  }) => MaterialApp(
    theme: light ? AppTheme.light : AppTheme.dark,
    locale: const Locale('zh', 'CN'),
    supportedLocales: const [Locale('zh', 'CN')],
    localizationsDelegates: GlobalMaterialLocalizations.delegates,
    builder: (context, child) => MediaQuery(
      data: MediaQuery.of(context).copyWith(
        textScaler: TextScaler.linear(textScale),
        disableAnimations: true,
        viewInsets: EdgeInsets.only(bottom: keyboardInset),
      ),
      child: child!,
    ),
    home: Scaffold(
      body:
          page ??
          Builder(
            builder: (context) => TextButton(
              key: const ValueKey('open-metadata-editor'),
              onPressed: () => showTrackMetadataEditor(
                context,
                library: library,
                track: library.source,
              ),
              child: const Text('编辑'),
            ),
          ),
    ),
  );

  Future<void> open(WidgetTester tester) async {
    await tester.tap(find.byKey(const ValueKey('open-metadata-editor')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('track-metadata-editor')), findsOneWidget);
  }

  Finder field(String name) => find.byKey(ValueKey('metadata-$name'));

  Future<void> edit(WidgetTester tester, String name, String value) async {
    await tester.ensureVisible(field(name));
    await tester.enterText(field(name), value);
    await tester.pump();
  }

  Future<void> save(WidgetTester tester) async {
    await tester.tap(find.byKey(const ValueKey('save-track-metadata')));
    await tester.pumpAndSettle();
  }

  testWidgets('saving an unchanged source makes no write', (tester) async {
    await initialize(tester);
    await tester.pumpWidget(host());
    await open(tester);
    await save(tester);
    expect(library.calls, isEmpty);
    expect(find.byKey(const ValueKey('track-metadata-editor')), findsNothing);
  });

  testWidgets(
    'only edited fields become overrides, including explicit clear and zero',
    (tester) async {
      await initialize(tester);
      await tester.pumpWidget(host());
      await open(tester);
      await edit(tester, 'title', '');
      await edit(tester, 'genre', 'temporary');
      await edit(tester, 'genre', '');
      await edit(tester, 'year', '0');
      await save(tester);
      final value = library.calls.single.$3!;
      expect(library.calls.single.$1, same(_track));
      expect(library.calls.single.$2, isNull);
      expect(value.title, '');
      expect(value.genre, '');
      expect(value.year, 0);
      expect(value.artist, isNull);
      expect(value.album, isNull);
      expect(value.albumArtist, isNull);
      expect(value.trackNumber, isNull);
      expect(value.discNumber, isNull);
      expect(library.source.title, '源标题');
      expect(find.text('歌曲信息已保存。'), findsOneWidget);
    },
  );

  testWidgets('untouched prior overrides survive another field edit', (
    tester,
  ) async {
    await initialize(tester);
    const previous = TrackMetadataOverride(
      sha1: _sha1,
      byteSize: 123,
      title: '个人标题',
      artist: '',
      discNumber: 0,
    );
    library.stored[_track.id] = previous;
    await tester.pumpWidget(host());
    await open(tester);
    expect(
      tester.widget<TextFormField>(field('title')).controller!.text,
      '个人标题',
    );
    await edit(tester, 'album', '个人专辑');
    await save(tester);
    final value = library.calls.single.$3!;
    expect(library.calls.single.$2, same(previous));
    expect(value.title, previous.title);
    expect(value.artist, '');
    expect(value.discNumber, 0);
    expect(value.album, '个人专辑');
    expect(value.year, isNull);
  });

  testWidgets('a stale content override is not copied onto the current file', (
    tester,
  ) async {
    await initialize(tester);
    const previous = TrackMetadataOverride(
      sha1: '2222222222222222222222222222222222222222',
      byteSize: 123,
      title: 'other file title',
      artist: 'other file artist',
    );
    library.stored[_track.id] = previous;
    await tester.pumpWidget(host());
    await open(tester);
    expect(
      tester.widget<TextFormField>(field('title')).controller!.text,
      _track.title,
    );
    await edit(tester, 'album', 'current file album');
    await save(tester);
    expect(library.calls.single.$2, same(previous));
    expect(library.calls.single.$3!.title, isNull);
    expect(library.calls.single.$3!.artist, isNull);
    expect(library.calls.single.$3!.sha1, _sha1);
  });

  testWidgets(
    'restoring source information clears the override instead of saving form edits',
    (tester) async {
      await initialize(tester);
      const previous = TrackMetadataOverride(
        sha1: _sha1,
        byteSize: 123,
        title: '个人标题',
      );
      library.stored[_track.id] = previous;
      await tester.pumpWidget(host());
      await open(tester);
      await edit(tester, 'year', 'not a number');
      await tester.tap(find.byKey(const ValueKey('reset-track-metadata')));
      await tester.pumpAndSettle();
      expect(library.calls.single.$2, same(previous));
      expect(library.calls.single.$3, isNull);
      expect(library.stored, isEmpty);
      expect(library.source.title, _track.title);
    },
  );

  testWidgets('invalid numeric input is shown near the field without saving', (
    tester,
  ) async {
    await initialize(tester);
    await tester.pumpWidget(host());
    await open(tester);
    for (final value in ['-1', '1.5', '10000']) {
      await edit(tester, 'year', value);
      await save(tester);
      expect(library.calls, isEmpty);
      expect(find.text('请输入 0–9999 的整数，或留空。'), findsOneWidget);
    }
    await edit(tester, 'year', '');
    await save(tester);
    expect(library.calls.single.$3!.year, 0);
  });

  testWidgets(
    'pending save disables repeated submission and failure can be retried safely',
    (tester) async {
      await initialize(tester);
      library.gate = Completer<void>();
      library.failSave = true;
      await tester.pumpWidget(host());
      await open(tester);
      await edit(tester, 'title', '个人标题');
      await tester.tap(find.byKey(const ValueKey('save-track-metadata')));
      await tester.pump();
      expect(library.calls, hasLength(1));
      expect(
        tester
            .widget<FilledButton>(
              find.byKey(const ValueKey('save-track-metadata')),
            )
            .onPressed,
        isNull,
      );
      expect(tester.widget<TextFormField>(field('title')).enabled, isFalse);
      expect(
        tester
            .widget<TextButton>(
              find.byKey(const ValueKey('reset-track-metadata')),
            )
            .onPressed,
        isNull,
      );
      library.gate!.complete();
      await tester.pumpAndSettle();
      expect(find.textContaining('保存未完成'), findsOneWidget);
      expect(find.textContaining('credential'), findsNothing);
      expect(library.stored, isEmpty);
      library.failSave = false;
      await save(tester);
      expect(library.calls, hasLength(2));
      expect(library.stored[_track.id]!.title, '个人标题');
      expect(find.byKey(const ValueKey('track-metadata-editor')), findsNothing);
    },
  );

  for (final light in [false, true]) {
    testWidgets(
      'error feedback has readable contrast in ${light ? 'light' : 'dark'} mode',
      (tester) async {
        await initialize(tester);
        library.failSave = true;
        await tester.pumpWidget(host(light: light));
        await open(tester);
        await edit(tester, 'year', '-1');
        await save(tester);
        final scheme = Theme.of(tester.element(field('year'))).colorScheme;
        final input = tester.widget<TextField>(
          find.descendant(of: field('year'), matching: find.byType(TextField)),
        );
        final fieldColor = input.decoration!.errorStyle!.color!;
        double contrast(Color a, Color b) {
          final first = a.computeLuminance();
          final second = b.computeLuminance();
          return ((first > second ? first : second) + 0.05) /
              ((first > second ? second : first) + 0.05);
        }

        expect(contrast(fieldColor, scheme.surface), greaterThanOrEqualTo(4.5));
        await edit(tester, 'year', '2025');
        await save(tester);
        final error = tester.widget<Text>(find.textContaining('保存未完成'));
        expect(
          contrast(error.style!.color!, scheme.errorContainer),
          greaterThanOrEqualTo(4.5),
        );
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets('keyboard insets keep the large-text form scrollable', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(375, 844);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await initialize(tester);
    await tester.pumpWidget(host(textScale: 2, keyboardInset: 300));
    await open(tester);
    await edit(tester, 'discNumber', '2');
    await save(tester);
    expect(library.calls.single.$3!.discNumber, 2);
    expect(tester.takeException(), isNull);
  });

  for (final size in [
    const Size(375, 600),
    const Size(844, 375),
    const Size(1280, 720),
  ]) {
    for (final light in [false, true]) {
      testWidgets(
        'metadata form fits $size ${light ? 'light' : 'dark'} with large text',
        (tester) async {
          tester.view.devicePixelRatio = 1;
          tester.view.physicalSize = size;
          addTearDown(tester.view.resetPhysicalSize);
          addTearDown(tester.view.resetDevicePixelRatio);
          await initialize(tester);
          await tester.pumpWidget(host(light: light, textScale: 3));
          await open(tester);
          expect(find.text('仅修改听泊中的歌曲信息，不会改写音频文件。'), findsOneWidget);
          await edit(tester, 'discNumber', '2');
          expect(tester.takeException(), isNull);
          await save(tester);
          expect(library.calls.single.$3!.discNumber, 2);
          expect(tester.takeException(), isNull);
        },
      );
    }
  }

  for (final section in ['library', 'favorites', 'playlist']) {
    testWidgets('$section exposes the same track metadata editor', (
      tester,
    ) async {
      await initialize(tester);
      await _drain(tester, library.toggleFavorite(_track.id));
      final creating = library.createPlaylistWithTracks('测试歌单', [_track.id]);
      var created = false;
      unawaited(creating.then((_) => created = true));
      for (var i = 0; i < 50 && !created; i++) {
        await tester.pump();
      }
      expect(created, isTrue);
      final page = switch (section) {
        'library' => LibraryPage(
          libraryController: library,
          playbackCoordinator: deps.playbackCoordinator,
          onManageSources: () {},
          compact: true,
        ),
        'favorites' => FavoritesPage(
          libraryController: library,
          playbackCoordinator: deps.playbackCoordinator,
          onBrowseLibrary: () {},
          compact: true,
        ),
        _ => PlaylistsPage(
          libraryController: library,
          playbackCoordinator: deps.playbackCoordinator,
          onBrowseLibrary: () {},
          compact: true,
        ),
      };
      await tester.pumpWidget(host(page: page));
      await tester.pumpAndSettle();
      if (section == 'playlist') {
        await tester.tap(find.text('测试歌单'));
        await tester.pumpAndSettle();
      }
      final tile = tester.widget<TrackListTile>(
        find.byType(TrackListTile).first,
      );
      expect(tile.onEditMetadata, isNotNull);
      expect(tile.editMetadataEnabled, isTrue);
      await tester.tap(
        find.descendant(
          of: find.byType(TrackListTile).first,
          matching: find.byType(PopupMenuButton<String>),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('编辑歌曲信息'));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('track-metadata-editor')),
        findsOneWidget,
      );
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(library.calls, isEmpty);
    });
  }

  testWidgets('temporary or unverified tracks have a disabled editing menu', (
    tester,
  ) async {
    await initialize(tester, source: _track.copyWith(isTemporary: true));
    await tester.pumpWidget(
      host(
        page: LibraryPage(
          libraryController: library,
          playbackCoordinator: deps.playbackCoordinator,
          onManageSources: () {},
          compact: true,
        ),
      ),
    );
    await tester.pumpAndSettle();
    final tile = tester.widget<TrackListTile>(find.byType(TrackListTile));
    expect(tile.editMetadataEnabled, isFalse);
    await tester.tap(find.byType(PopupMenuButton<String>).last);
    await tester.pumpAndSettle();
    final item = tester.widget<PopupMenuItem<String>>(
      find.widgetWithText(PopupMenuItem<String>, '编辑歌曲信息'),
    );
    expect(item.enabled, isFalse);
    expect(find.byKey(const ValueKey('track-metadata-editor')), findsNothing);
  });
}
