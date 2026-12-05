import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
// Fault injection for the platform write acknowledgement of the direct dependency.
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:tuneberth/app/app_dependencies.dart';
import 'package:tuneberth/app/app_theme.dart';
import 'package:tuneberth/core/storage/app_preferences.dart';
import 'package:tuneberth/features/library/data/android_saf_library.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/playback/data/audio_focus_playback_engine.dart';
import 'package:tuneberth/features/playback/data/media_kit_playback_engine.dart';
import 'package:tuneberth/features/playback/data/saf_playback_engine.dart';
import 'package:tuneberth/features/playback/domain/audio_focus_session.dart';
import 'package:tuneberth/features/playback/domain/playback_engine.dart';
import 'package:tuneberth/features/playback/domain/playback_session_snapshot.dart';
import 'package:tuneberth/features/playback/domain/playback_source.dart';
import 'package:tuneberth/features/playback/domain/system_media_session.dart';
import 'package:tuneberth/features/playback/presentation/now_playing_sheet.dart';

final class _RateEngine extends NoopPlaybackEngine
    implements PlaybackRateControl {
  final applied = <double>[];
  final loaded = <PlaybackSource>[];
  Future<void> Function(double)? onRate;
  double actual = 1;
  bool applyBeforeAck = false;
  int plays = 0;
  int concurrent = 0;
  int maxConcurrent = 0;
  Completer<void>? volumeGate;

  @override
  Future<void> setVolume(double volume) => volumeGate?.future ?? Future.value();

  @override
  bool get supportsPlaybackRate => true;
  @override
  double get playbackRate => actual;
  @override
  Future<void> setPlaybackRate(double rate) async {
    PlaybackRates.validate(rate);
    concurrent++;
    if (concurrent > maxConcurrent) maxConcurrent = concurrent;
    try {
      applied.add(rate);
      if (applyBeforeAck) actual = rate;
      await onRate?.call(rate);
      actual = rate;
    } finally {
      concurrent--;
    }
  }

  @override
  Future<void> load(
    PlaybackSource source, {
    Duration position = Duration.zero,
  }) {
    loaded.add(source);
    return super.load(source, position: position);
  }

  @override
  Future<void> play() {
    plays++;
    return super.play();
  }
}

final class _FailingStore extends InMemorySharedPreferencesStore {
  _FailingStore() : super.empty();
  bool failRate = false;
  @override
  Future<bool> setValue(String valueType, String key, Object value) {
    if (failRate && key.endsWith('tuneberth.playback.rate')) {
      return Future.value(false);
    }
    return super.setValue(valueType, key, value);
  }
}

final class _MediaSession implements SystemMediaSession {
  final states = <PlaybackState>[];

  @override
  void bindControls(SystemMediaControls controls) {}
  @override
  Future<void> updateMetadata(MusicTrack? track) async {}
  @override
  Future<void> updateQueueMetadata(
    List<MusicTrack> tracks,
    int currentIndex,
  ) async {}
  @override
  Future<void> updatePlaybackState(
    PlaybackState state, {
    bool canGoNext = false,
    bool canGoPrevious = false,
  }) async => states.add(state);
  @override
  Future<void> dispose() async {}
}

final class _Focus implements AudioFocusSession {
  int requests = 0;
  @override
  Stream<AudioFocusInterruption> get interruptions => const Stream.empty();
  @override
  Stream<void> get becomingNoisy => const Stream.empty();
  @override
  Future<bool> requestFocus() async {
    requests++;
    return true;
  }

  @override
  Future<void> abandonFocus() async {}
}

/// SDK completed futures and controller done events can cross the real and
/// widget-test zones. Drain both; pumping FakeAsync alone strands cleanup.
Future<void> _drainWidgetAction(
  WidgetTester tester,
  Future<void> Function() action,
) async {
  var done = false;
  Object? failure;
  StackTrace? trace;
  unawaited(
    Future.sync(action).then(
      (_) => done = true,
      onError: (Object error, StackTrace stack) {
        failure = error;
        trace = stack;
        done = true;
      },
    ),
  );
  for (var attempt = 0; attempt < 300 && !done; attempt++) {
    await tester.pump(const Duration(milliseconds: 16));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 1)),
    );
  }
  expect(done, isTrue, reason: 'playback-rate widget cleanup did not finish');
  if (failure != null) Error.throwWithStackTrace(failure!, trace!);
}

Future<void> Function() _widgetCleanup(
  WidgetTester tester,
  AppDependencies dependencies,
) {
  Future<void>? closing;
  Future<void> close() =>
      _drainWidgetAction(tester, () => closing ??= dependencies.dispose());
  addTearDown(close);
  return close;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test(
    'rate preferences restore, reject pollution, clamp finite ranges',
    () async {
      final prefs = await AppPreferences.load();
      expect(prefs.playbackRate, 1);
      await prefs.setPlaybackRate(1.5);
      final raw = await SharedPreferences.getInstance();
      await raw.reload();
      expect(AppPreferences.fromSharedPreferences(raw).playbackRate, 1.5);
      for (final value in [double.nan, double.infinity, -double.infinity]) {
        await raw.setDouble('tuneberth.playback.rate', value);
        expect(prefs.playbackRate, 1);
        await expectLater(prefs.setPlaybackRate(value), throwsArgumentError);
      }
      await raw.setString('tuneberth.playback.rate', '1.5');
      expect(prefs.playbackRate, 1);
      await raw.setBool('tuneberth.playback.rate', true);
      expect(prefs.playbackRate, 1);
      await raw.setInt('tuneberth.playback.rate', 2);
      expect(prefs.playbackRate, 2);
      await raw.setDouble('tuneberth.playback.rate', 99);
      expect(prefs.playbackRate, 2);
      await raw.setDouble('tuneberth.playback.rate', 0.01);
      expect(prefs.playbackRate, 0.5);
    },
  );

  test(
    'restore is paused without source I/O; switch and stop retain rate',
    () async {
      final prefs = await AppPreferences.load();
      await prefs.setPlaybackRate(1.5);
      final directory = await Directory.systemTemp.createTemp('rate-test-');
      final file = await File('${directory.path}/test.wav').writeAsBytes([0]);
      final tracks = [
        for (var i = 0; i < 2; i++)
          MusicTrack(
            id: 'rate:$i',
            sourceId: 'local',
            sourceType: MusicSourceType.local,
            title: 'Track $i',
            filePath: file.path,
            duration: const Duration(minutes: 3),
          ),
      ];
      await prefs.setPlaybackSession(
        PlaybackSessionSnapshot(
          queueIds: tracks.map((track) => track.id).toList(),
          currentIndex: 0,
          position: const Duration(seconds: 12),
        ),
      );
      final engine = _RateEngine();
      final deps = AppDependencies.createInMemory(
        preferences: prefs,
        playbackEngine: engine,
      );
      try {
        await Future<void>.delayed(Duration.zero);
        final coordinator = deps.playbackCoordinator;
        await coordinator.restoreSession(availableTracks: tracks);
        expect(coordinator.playbackRate, 1.5);
        expect(coordinator.status, PlaybackStatus.paused);
        expect(engine.loaded, isEmpty);
        expect(engine.plays, 0);
        await coordinator.play();
        await coordinator.next();
        await coordinator.stop();
        expect(engine.actual, 1.5);
        expect(coordinator.state.playbackRate, 1.5);
        expect(prefs.playbackRate, 1.5);
      } finally {
        await deps.dispose();
        await directory.delete(recursive: true);
      }
    },
  );

  test(
    'rapid selection serializes, merges and only saves confirmed rate',
    () async {
      final prefs = await AppPreferences.load();
      final engine = _RateEngine();
      final deps = AppDependencies.createInMemory(
        preferences: prefs,
        playbackEngine: engine,
      );
      try {
        await Future<void>.delayed(Duration.zero);
        engine.applied.clear();
        final entered = Completer<void>();
        final release = Completer<void>();
        engine.onRate = (value) async {
          if (value == 1.25) {
            entered.complete();
            await release.future;
          }
        };
        final one = deps.playbackCoordinator.setPlaybackRate(1.25);
        await entered.future;
        final two = deps.playbackCoordinator.setPlaybackRate(1.5);
        final three = deps.playbackCoordinator.setPlaybackRate(2);
        expect(deps.playbackCoordinator.playbackRate, 1);
        expect(prefs.playbackRate, 1);
        release.complete();
        await Future.wait([one, two, three]);
        expect(engine.applied, [1.25, 2]);
        expect(engine.maxConcurrent, 1);
        expect(prefs.playbackRate, 2);
        expect(deps.playbackCoordinator.playbackRate, 2);
        engine.onRate = (_) async => throw StateError('native rejected');
        await expectLater(
          deps.playbackCoordinator.setPlaybackRate(0.5),
          throwsStateError,
        );
        expect(prefs.playbackRate, 2);
        expect(deps.playbackCoordinator.playbackRate, 2);
        expect(deps.playbackCoordinator.playbackRateError, isNotNull);
        engine.onRate = null;
        await deps.playbackCoordinator.setPlaybackRate(1);
        expect(deps.playbackCoordinator.playbackRateError, isNull);
        expect(prefs.playbackRate, 1);
      } finally {
        await deps.dispose();
      }
    },
  );

  test(
    'an in-flight user choice supersedes delayed startup restoration',
    () async {
      final prefs = await AppPreferences.load();
      await prefs.setPlaybackRate(0.5);
      final volume = Completer<void>();
      final started = Completer<void>();
      final release = Completer<void>();
      final engine = _RateEngine()..volumeGate = volume;
      engine.onRate = (_) async {
        started.complete();
        await release.future;
      };
      final deps = AppDependencies.createInMemory(
        preferences: prefs,
        playbackEngine: engine,
      );
      try {
        final setting = deps.playbackCoordinator.setPlaybackRate(2);
        await started.future;
        volume.complete();
        await Future<void>.delayed(Duration.zero);
        release.complete();
        await setting;
        expect(engine.applied, [2]);
        expect(deps.playbackCoordinator.playbackRate, 2);
        expect(prefs.playbackRate, 2);
      } finally {
        if (!volume.isCompleted) volume.complete();
        if (!release.isCompleted) release.complete();
        await deps.dispose();
      }
    },
  );

  test(
    'an applied rate with a failed acknowledgement is reported but not saved',
    () async {
      final prefs = await AppPreferences.load();
      final engine = _RateEngine();
      final media = _MediaSession();
      final deps = AppDependencies.createInMemory(
        preferences: prefs,
        playbackEngine: engine,
        mediaSession: media,
      );
      try {
        await Future<void>.delayed(Duration.zero);
        await deps.playbackCoordinator.setPlaybackRate(1.25);
        engine
          ..applyBeforeAck = true
          ..onRate = (_) async =>
              throw StateError('Native acknowledgement failed');
        await expectLater(
          deps.playbackCoordinator.setPlaybackRate(2),
          throwsStateError,
        );
        expect(engine.actual, 2);
        expect(deps.playbackCoordinator.playbackRate, 2);
        expect(media.states.last.playbackRate, 2);
        expect(deps.playbackCoordinator.playbackRateError, isNotNull);
        expect(prefs.playbackRate, 1.25);
        engine.onRate = null;
        await deps.playbackCoordinator.setPlaybackRate(2);
        expect(prefs.playbackRate, 2);
        expect(deps.playbackCoordinator.playbackRateError, isNull);
      } finally {
        await deps.dispose();
      }
    },
  );

  test(
    'failed disk write keeps actual rate but restores durable preference',
    () async {
      final store = _FailingStore();
      SharedPreferencesStorePlatform.instance = store;
      final prefs = await AppPreferences.load();
      final engine = _RateEngine();
      final deps = AppDependencies.createInMemory(
        preferences: prefs,
        playbackEngine: engine,
      );
      try {
        await Future<void>.delayed(Duration.zero);
        await deps.playbackCoordinator.setPlaybackRate(1.25);
        store.failRate = true;
        await expectLater(
          deps.playbackCoordinator.setPlaybackRate(2),
          throwsStateError,
        );
        expect(deps.playbackCoordinator.playbackRate, 2);
        expect(deps.playbackCoordinator.playbackRateError, isNotNull);
        expect(prefs.playbackRate, 1.25);
      } finally {
        await deps.dispose();
      }
    },
  );

  test(
    'unsupported engines do not claim rate support or save changes',
    () async {
      final prefs = await AppPreferences.load();
      await prefs.setPlaybackRate(1.5);
      final deps = AppDependencies.createInMemory(preferences: prefs);
      try {
        expect(deps.playbackCoordinator.supportsPlaybackRate, isFalse);
        expect(deps.playbackCoordinator.playbackRate, 1);
        await expectLater(
          deps.playbackCoordinator.setPlaybackRate(2),
          throwsUnsupportedError,
        );
        expect(prefs.playbackRate, 1.5);
      } finally {
        await deps.dispose();
      }
    },
  );

  test(
    'SAF and focus forward optional rate without loading media or taking focus',
    () async {
      final engine = _RateEngine();
      final library = AndroidSafLibrary();
      final focus = _Focus();
      final saf = SafPlaybackEngine(engine: engine, library: library);
      final wrapped = AudioFocusPlaybackEngine(engine: saf, session: focus);
      try {
        expect(wrapped.supportsPlaybackRate, isTrue);
        await wrapped.setPlaybackRate(1.75);
        expect(wrapped.playbackRate, 1.75);
        expect(engine.applied, [1.75]);
        expect(engine.loaded, isEmpty);
        expect(focus.requests, 0);
        await wrapped.stop();
        expect(wrapped.playbackRate, 1.75);
      } finally {
        await wrapped.dispose();
        await library.dispose();
      }
      final unsupportedLibrary = AndroidSafLibrary();
      final unsupported = AudioFocusPlaybackEngine(
        engine: SafPlaybackEngine(
          engine: NoopPlaybackEngine(),
          library: unsupportedLibrary,
        ),
        session: _Focus(),
      );
      try {
        expect(unsupported.supportsPlaybackRate, isFalse);
        await expectLater(
          unsupported.setPlaybackRate(1.5),
          throwsUnsupportedError,
        );
        expect(unsupported.playbackRate, 1);
      } finally {
        await unsupported.dispose();
        await unsupportedLibrary.dispose();
      }
    },
  );

  test(
    'close waits for a pending rate mutation before engine cleanup',
    () async {
      final engine = _RateEngine();
      final deps = AppDependencies.createInMemory(playbackEngine: engine);
      await Future<void>.delayed(Duration.zero);
      final entered = Completer<void>();
      final release = Completer<void>();
      engine.onRate = (_) async {
        entered.complete();
        await release.future;
      };
      final setting = deps.playbackCoordinator.setPlaybackRate(1.5);
      await entered.future;
      var closed = false;
      final closing = deps.dispose().then((_) => closed = true);
      await Future<void>.delayed(Duration.zero);
      expect(closed, isFalse);
      release.complete();
      await setting;
      await closing;
      expect(engine.actual, 1.5);
    },
  );

  testWidgets(
    'rate menu selects actual speed and hides for unsupported engine',
    (tester) async {
      final prefs = await AppPreferences.load();
      final engine = _RateEngine();
      var deps = AppDependencies.createInMemory(
        preferences: prefs,
        playbackEngine: engine,
      );
      final closeFirst = _widgetCleanup(tester, deps);
      const track = MusicTrack(
        id: 'rate-ui',
        sourceId: 'local',
        sourceType: MusicSourceType.local,
        title: 'A long recording',
        artist: 'Artist',
      );
      await prefs.setPlaybackSession(
        PlaybackSessionSnapshot(
          queueIds: [track.id],
          currentIndex: 0,
          position: Duration.zero,
        ),
      );
      await deps.playbackCoordinator.restoreSession(availableTracks: [track]);
      Future<void> pump() async {
        await tester.pumpWidget(
          MaterialApp(
            theme: AppTheme.dark,
            home: Scaffold(
              body: NowPlayingSheet(
                coordinator: deps.playbackCoordinator,
                libraryController: deps.libraryController,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
      }

      await pump();
      await tester.ensureVisible(
        find.byKey(const ValueKey('playback-rate-menu')),
      );
      await tester.tap(find.byKey(const ValueKey('playback-rate-menu')));
      await tester.pumpAndSettle();
      expect(find.text('1× · 正常速度'), findsOneWidget);
      await tester.tap(
        find.byWidgetPredicate(
          (widget) =>
              widget is CheckedPopupMenuItem<double> && widget.value == 1.5,
        ),
      );
      await tester.pumpAndSettle();
      expect(deps.playbackCoordinator.playbackRate, 1.5);
      expect(find.text('1.5× 播放速度'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await closeFirst();
      deps = AppDependencies.createInMemory(preferences: prefs);
      final closeSecond = _widgetCleanup(tester, deps);
      await deps.playbackCoordinator.restoreSession(availableTracks: [track]);
      await pump();
      expect(find.byKey(const ValueKey('playback-rate-menu')), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
      await closeSecond();
    },
  );

  for (final size in [const Size(1280, 800), const Size(390, 844)]) {
    testWidgets('rate picker fits ${size.width.toInt()} viewport', (
      tester,
    ) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final destination = Platform.environment['TUNEBERTH_CAPTURE_DIR'];
      if (destination != null) {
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
          }
        });
      }
      final prefs = await AppPreferences.load();
      await prefs.setPlaybackSession(
        PlaybackSessionSnapshot(
          queueIds: ['rate-capture'],
          currentIndex: 0,
          position: const Duration(seconds: 42),
        ),
      );
      final deps = AppDependencies.createInMemory(
        preferences: prefs,
        playbackEngine: _RateEngine(),
      );
      final close = _widgetCleanup(tester, deps);
      await deps.playbackCoordinator.restoreSession(
        availableTracks: const [
          MusicTrack(
            id: 'rate-capture',
            sourceId: 'local',
            sourceType: MusicSourceType.local,
            title: '雨夜长谈：音乐与时间',
            artist: '听泊电台',
            extension: 'flac',
            duration: Duration(minutes: 30),
          ),
        ],
      );
      final boundary = GlobalKey();
      try {
        for (final light in [false, true]) {
          final base = light ? AppTheme.light : AppTheme.dark;
          await tester.pumpWidget(
            RepaintBoundary(
              key: boundary,
              child: MaterialApp(
                debugShowCheckedModeBanner: false,
                theme: destination == null
                    ? base
                    : base.copyWith(
                        textTheme: base.textTheme.apply(
                          fontFamily: 'Microsoft YaHei',
                        ),
                      ),
                home: Scaffold(
                  body: NowPlayingSheet(
                    coordinator: deps.playbackCoordinator,
                    libraryController: deps.libraryController,
                  ),
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
          await tester.ensureVisible(
            find.byKey(const ValueKey('playback-rate-menu')),
          );
          await tester.tap(find.byKey(const ValueKey('playback-rate-menu')));
          await tester.pumpAndSettle();
          expect(find.text('0.5×'), findsOneWidget);
          expect(find.text('2×'), findsOneWidget);
          expect(tester.takeException(), isNull);
          if (destination != null) {
            await tester.runAsync(() async {
              final render =
                  boundary.currentContext!.findRenderObject()!
                      as RenderRepaintBoundary;
              final image = await render.toImage(pixelRatio: 1);
              try {
                final bytes = await image.toByteData(
                  format: ui.ImageByteFormat.png,
                );
                final file = File(
                  '$destination/rate-${size.width.toInt()}-${light ? 'light' : 'dark'}.png',
                );
                await file.parent.create(recursive: true);
                await file.writeAsBytes(bytes!.buffer.asUint8List());
              } finally {
                image.dispose();
              }
            });
          }
          await tester.tap(
            find.byWidgetPredicate(
              (widget) =>
                  widget is CheckedPopupMenuItem<double> && widget.value == 1,
            ),
          );
          await tester.pumpAndSettle();
        }
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await close();
      }
    });
  }
}
