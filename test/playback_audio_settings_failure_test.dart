import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
// Fault injection at the preference acknowledgement boundary.
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:tuneberth/app/app_dependencies.dart';
import 'package:tuneberth/app/app_theme.dart';
import 'package:tuneberth/core/storage/app_preferences.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/playback/data/media_kit_playback_engine.dart';
import 'package:tuneberth/features/playback/domain/playback_session_snapshot.dart';
import 'package:tuneberth/features/playback/presentation/now_playing_sheet.dart';
import 'package:tuneberth/features/playback/presentation/player_bar.dart';

const _saveFailure = '音量与静音状态已生效，但设置未能保存，请重试。';
const _nativeFailure = '音量或静音状态未能调整，请重试。';
final _captureBoundary = GlobalKey();
var _captureFontsLoaded = false;

Future<void> _prepareCaptureFonts(WidgetTester tester) async {
  if (_captureFontsLoaded ||
      Platform.environment['TUNEBERTH_CAPTURE_DIR'] == null) {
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
      _captureFontsLoaded = true;
    }
  });
}

ThemeData _theme({bool light = false}) {
  final base = light ? AppTheme.light : AppTheme.dark;
  return _captureFontsLoaded
      ? base.copyWith(
          textTheme: base.textTheme.apply(fontFamily: 'Microsoft YaHei'),
        )
      : base;
}

Future<void> _capture(WidgetTester tester, String name) async {
  final root = Platform.environment['TUNEBERTH_CAPTURE_DIR'];
  if (root == null) return;
  await tester.pumpAndSettle();
  final boundary =
      _captureBoundary.currentContext!.findRenderObject()!
          as RenderRepaintBoundary;
  await tester.runAsync(() async {
    final image = await boundary.toImage(pixelRatio: 1);
    try {
      final data = await image.toByteData(format: ui.ImageByteFormat.png);
      await Directory(root).create(recursive: true);
      await File('$root/$name.png')
          .writeAsBytes(data!.buffer.asUint8List(), flush: true);
    } finally {
      image.dispose();
    }
  });
}

final class _AudioEngine extends NoopPlaybackEngine {
  _AudioEngine(this.events);
  final List<String> events;
  double actualVolume = 0.7;
  bool actualMuted = false;
  bool failVolume = false;
  bool failMute = false;

  @override
  Future<void> setVolume(double volume) async {
    events.add('native.volume');
    if (failVolume) throw StateError('Private native volume diagnostic');
    actualVolume = volume;
  }

  @override
  Future<void> setMuted(bool muted) async {
    events.add('native.muted');
    if (failMute) throw StateError('Private native mute diagnostic');
    actualMuted = muted;
  }
}

final class _AudioStore extends InMemorySharedPreferencesStore {
  _AudioStore(this.events) : super.empty();
  final List<String> events;
  bool failMuted = false;
  bool failMode = false;
  bool throwWrites = false;

  @override
  Future<bool> setValue(String valueType, String key, Object value) {
    if (key.endsWith('tuneberth.playback.mode') && failMode) {
      return Future.value(false);
    }
    if (key.endsWith('tuneberth.playback.muted')) {
      events.add('save.muted');
      if (failMuted) {
        if (throwWrites) throw StateError('Private preference storage path');
        return Future.value(false);
      }
    } else if (key.endsWith('tuneberth.playback.volume')) {
      events.add('save.volume');
    }
    return super.setValue(valueType, key, value);
  }
}

Future<void> _action(
  WidgetTester tester,
  Future<void> Function() action,
) async {
  var done = false;
  Object? failure;
  StackTrace? stack;
  unawaited(
    Future<void>.sync(action).then(
      (_) => done = true,
      onError: (Object error, StackTrace trace) {
        failure = error;
        stack = trace;
        done = true;
      },
    ),
  );
  for (var attempt = 0; attempt < 200 && !done; attempt++) {
    await tester.pump(const Duration(milliseconds: 16));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 1)),
    );
  }
  expect(done, isTrue, reason: 'Audio settings action did not drain');
  if (failure != null) Error.throwWithStackTrace(failure!, stack!);
}

Future<({AppDependencies deps, AppPreferences prefs, _AudioEngine engine})>
_fixture(
  WidgetTester tester,
  List<String> events, {
  bool initiallyMuted = false,
}) async {
  final prefs = await AppPreferences.load();
  await prefs.setVolume(0.35);
  await prefs.setMuted(initiallyMuted);
  await prefs.setPlaybackSession(
    PlaybackSessionSnapshot(
      queueIds: ['local:audio-feedback'],
      currentIndex: 0,
      position: Duration.zero,
    ),
  );
  final engine = _AudioEngine(events);
  final deps = AppDependencies.createInMemory(
    preferences: prefs,
    playbackEngine: engine,
  );
  const track = MusicTrack(
    id: 'local:audio-feedback',
    sourceId: 'library',
    sourceType: MusicSourceType.local,
    title: '音量反馈测试',
    duration: Duration(minutes: 3),
  );
  deps.libraryController.seedTracksForTesting([track]);
  await _action(
    tester,
    () => deps.playbackCoordinator.restoreSession(availableTracks: [track]),
  );
  expect(engine.actualVolume, 0.35);
  expect(engine.actualMuted, initiallyMuted);
  events.clear();
  return (deps: deps, prefs: prefs, engine: engine);
}

Widget _bar(AppDependencies deps) => RepaintBoundary(
  key: _captureBoundary,
  child: MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: _theme(),
    home: Scaffold(
      bottomNavigationBar: PlayerBar(
        compact: false,
        coordinator: deps.playbackCoordinator,
        libraryController: deps.libraryController,
      ),
    ),
  ),
);

Finder _volumeSlider() =>
    find.byWidgetPredicate((widget) => widget is Slider && widget.max == 1);

Future<void> _tapVolume(WidgetTester tester) async {
  final rect = tester.getRect(_volumeSlider());
  await tester.tapAt(Offset(rect.right - 24, rect.center.dy));
  await tester.pumpAndSettle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late List<String> events;
  late _AudioStore store;
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    events = [];
    store = _AudioStore(events);
    SharedPreferencesStorePlatform.instance = store;
  });

  testWidgets(
    'mode save rejection still publishes the applied mode to listeners',
    (tester) async {
      final f = await _fixture(tester, events);
      final playback = f.deps.playbackCoordinator;
      var notifications = 0;
      playback.addListener(() => notifications++);
      try {
        await tester.pumpWidget(_bar(f.deps));
        expect(playback.mode.name, 'repeatAll');
        store.failMode = true;
        Object? failure;
        await _action(tester, () async {
          try {
            await playback.cyclePlaybackMode();
          } catch (error) {
            failure = error;
          }
        });
        expect(failure, isA<StateError>());
        await tester.pumpAndSettle();
        expect(playback.mode.name, 'repeatOne');
        expect(notifications, greaterThan(0));
        expect(find.byTooltip('单曲循环'), findsOneWidget);
        expect(f.prefs.playbackMode, 'repeatAll');
        expect(f.prefs.playbackSession, isNotNull);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await _action(tester, f.deps.dispose);
      }
    },
  );

  for (final throwWrites in [false, true]) {
    testWidgets(
      'bar volume completes native unmute and volume despite ${throwWrites ? 'throwing' : 'false'} save ACK',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(1280, 800));
        await _prepareCaptureFonts(tester);
        final f = await _fixture(tester, events, initiallyMuted: true);
        try {
          await tester.pumpWidget(_bar(f.deps));
          store
            ..failMuted = true
            ..throwWrites = throwWrites;
          await _tapVolume(tester);
          expect(events.take(2), ['native.muted', 'native.volume']);
          expect(events, containsAllInOrder(['save.muted', 'save.volume']));
          expect(f.engine.actualMuted, isFalse);
          expect(f.engine.actualVolume, greaterThan(0.5));
          expect(f.deps.playbackCoordinator.volume, f.engine.actualVolume);
          expect(f.deps.playbackCoordinator.muted, isFalse);
          expect(
            tester.widget<Slider>(_volumeSlider()).value,
            f.engine.actualVolume,
          );
          expect(find.byTooltip('静音'), findsOneWidget);
          expect(find.text(_saveFailure), findsOneWidget);
          expect(find.textContaining('Private'), findsNothing);
          expect(tester.takeException(), isNull);
          if (!throwWrites) {
            await _capture(tester, 'audio-volume-save-failure-1280-dark');
          }
          final nativeCalls = events
              .where((event) => event.startsWith('native.'))
              .length;
          store.failMuted = false;
          await tester.tap(find.text('重试保存'));
          await tester.pumpAndSettle();
          expect(f.prefs.muted, isFalse);
          expect(f.prefs.volume, f.engine.actualVolume);
          expect(
            events.where((event) => event.startsWith('native.')).length,
            nativeCalls,
          );
          expect(tester.takeException(), isNull);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          await _action(tester, f.deps.dispose);
          await tester.binding.setSurfaceSize(null);
        }
      },
    );

    testWidgets(
      'bar mute displays actual audio and retries persistence without toggling ($throwWrites)',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(1280, 800));
        final f = await _fixture(tester, events);
        try {
          await tester.pumpWidget(_bar(f.deps));
          store
            ..failMuted = true
            ..throwWrites = throwWrites;
          await tester.tap(find.byTooltip('静音'));
          await tester.pumpAndSettle();
          expect(f.engine.actualMuted, isTrue);
          expect(f.deps.playbackCoordinator.muted, isTrue);
          expect(find.byTooltip('取消静音'), findsOneWidget);
          expect(tester.widget<Slider>(_volumeSlider()).value, 0);
          expect(find.text(_saveFailure), findsOneWidget);
          expect(tester.takeException(), isNull);
          final nativeCalls = events
              .where((event) => event.startsWith('native.'))
              .length;
          store.failMuted = false;
          await tester.tap(find.text('重试保存'));
          await tester.pumpAndSettle();
          expect(f.prefs.muted, isTrue);
          expect(f.engine.actualMuted, isTrue);
          expect(
            events.where((event) => event.startsWith('native.')).length,
            nativeCalls,
          );
          expect(tester.takeException(), isNull);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          await _action(tester, f.deps.dispose);
          await tester.binding.setSurfaceSize(null);
        }
      },
    );

    testWidgets(
      'real modal sheet keeps mute save feedback above its content ($throwWrites)',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(390, 844));
        await _prepareCaptureFonts(tester);
        final f = await _fixture(tester, events);
        try {
          await tester.pumpWidget(
            RepaintBoundary(
              key: _captureBoundary,
              child: MaterialApp(
                debugShowCheckedModeBanner: false,
                theme: _theme(light: true),
                builder: (context, child) => MediaQuery(
                  data: MediaQuery.of(context).copyWith(
                    padding: const EdgeInsets.only(top: 24, bottom: 24),
                    viewPadding: const EdgeInsets.only(top: 24, bottom: 24),
                  ),
                  child: child!,
                ),
                home: Scaffold(
                  body: Builder(
                    builder: (context) => TextButton(
                      onPressed: () => showNowPlayingSheet(
                        context,
                        coordinator: f.deps.playbackCoordinator,
                        libraryController: f.deps.libraryController,
                      ),
                      child: const Text('打开正在播放'),
                    ),
                  ),
                ),
              ),
            ),
          );
          await tester.tap(find.text('打开正在播放'));
          await tester.pumpAndSettle();
          store
            ..failMuted = true
            ..throwWrites = throwWrites;
          await tester.ensureVisible(find.byTooltip('静音'));
          await tester.tap(find.byTooltip('静音'));
          await tester.pumpAndSettle();
          expect(f.engine.actualMuted, isTrue);
          expect(find.byTooltip('取消静音'), findsOneWidget);
          expect(find.text(_saveFailure), findsOneWidget);
          final sheet = tester.getRect(find.byType(NowPlayingSheet));
          final feedback = tester.getRect(find.byType(SnackBar));
          expect(feedback.top, greaterThanOrEqualTo(sheet.top));
          expect(feedback.bottom, lessThanOrEqualTo(sheet.bottom));
          // The Material background may fill the navigation area; its text
          // and retry target must stay above that area.
          expect(
            tester.getRect(find.text(_saveFailure)).bottom,
            lessThanOrEqualTo(844 - 24),
          );
          expect(
            tester.getRect(find.text('重试保存')).bottom,
            lessThanOrEqualTo(844 - 24),
          );
          expect(tester.takeException(), isNull);
          if (!throwWrites) {
            await _capture(
              tester,
              'audio-mute-sheet-save-failure-390-light-safe-area',
            );
          }
          store.failMuted = false;
          await tester.tap(find.text('重试保存'));
          await tester.pumpAndSettle();
          expect(f.prefs.muted, isTrue);
          expect(f.engine.actualMuted, isTrue);
          expect(tester.takeException(), isNull);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          await _action(tester, f.deps.dispose);
          await tester.binding.setSurfaceSize(null);
        }
      },
    );
  }

  for (final failMute in [false, true]) {
    testWidgets(
      'native ${failMute ? 'mute' : 'volume'} failure stays visible and never reports a save failure',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(1280, 800));
        final f = await _fixture(tester, events, initiallyMuted: !failMute);
        try {
          await tester.pumpWidget(_bar(f.deps));
          if (failMute) {
            f.engine.failMute = true;
            await tester.tap(find.byTooltip('静音'));
            await tester.pumpAndSettle();
            expect(f.engine.actualMuted, isFalse);
            expect(f.deps.playbackCoordinator.muted, isFalse);
            expect(find.byTooltip('静音'), findsOneWidget);
          } else {
            f.engine.failVolume = true;
            await _tapVolume(tester);
            expect(f.engine.actualMuted, isFalse);
            expect(f.deps.playbackCoordinator.muted, isFalse);
            expect(f.deps.playbackCoordinator.volume, f.engine.actualVolume);
            expect(tester.widget<Slider>(_volumeSlider()).value, 0.35);
          }
          expect(events.where((event) => event.startsWith('save.')), isEmpty);
          expect(find.text(_nativeFailure), findsOneWidget);
          expect(find.text(_saveFailure), findsNothing);
          expect(find.text('重试保存'), findsNothing);
          expect(find.textContaining('Private'), findsNothing);
          expect(tester.takeException(), isNull);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          await _action(tester, f.deps.dispose);
          await tester.binding.setSurfaceSize(null);
        }
      },
    );
  }
}
