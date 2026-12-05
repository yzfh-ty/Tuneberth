import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tuneberth/app/app_dependencies.dart';
import 'package:tuneberth/app/app_theme.dart';
import 'package:tuneberth/core/storage/app_preferences.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/playback/data/media_kit_playback_engine.dart';
import 'package:tuneberth/features/playback/domain/playback_engine.dart';
import 'package:tuneberth/features/playback/domain/playback_source.dart';
import 'package:tuneberth/features/playback/domain/system_media_health.dart';
import 'package:tuneberth/features/playback/domain/system_media_session.dart';
import 'package:tuneberth/features/settings/presentation/settings_page.dart';

const _unconfirmed = SystemMediaHealth(
  status: SystemMediaStatus.unconfirmed,
  message: '已向 Windows 发送播放信息，请在系统面板或使用媒体键确认是否可用。',
  canRepublish: true,
);
const _degraded = SystemMediaHealth(
  status: SystemMediaStatus.degraded,
  message: '系统媒体控制暂不可用，请确认当前桌面会话可用后重新连接。',
  canReconnect: true,
);
const _ready = SystemMediaHealth(
  status: SystemMediaStatus.ready,
  message: '系统媒体控制已连接',
);
const _restartRequired = SystemMediaHealth(
  status: SystemMediaStatus.restartRequired,
  message: '系统媒体服务未能启动或连接已中断，本次会话无法安全重新连接。请完全退出后重新打开听泊；若仍无法使用，请更新应用或检查平台配置。',
);

final class _Session implements SystemMediaSession, SystemMediaDiagnostics {
  _Session([this._health = _unconfirmed]);

  final _changes = StreamController<SystemMediaHealth>.broadcast(sync: true);
  SystemMediaHealth _health;
  Future<void> Function()? onReconnect;
  Future<void> Function()? onRepublish;
  int reconnectCalls = 0;
  int republishCalls = 0;

  void emit(SystemMediaHealth value) {
    _health = value;
    _changes.add(value);
  }

  @override
  SystemMediaHealth get health => _health;
  @override
  Stream<SystemMediaHealth> get healthChanges => _changes.stream;
  @override
  Future<void> reconnect() async {
    reconnectCalls++;
    await onReconnect?.call();
  }

  @override
  Future<void> republishLatest() async {
    republishCalls++;
    await onRepublish?.call();
  }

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
  }) async {}
  @override
  Future<void> dispose() => _changes.close();
}

final class _Engine extends NoopPlaybackEngine {
  final operations = <String>[];

  @override
  Future<void> load(
    PlaybackSource source, {
    Duration position = Duration.zero,
  }) {
    operations.add('load');
    return super.load(source, position: position);
  }

  @override
  Future<void> play() {
    operations.add('play');
    return super.play();
  }

  @override
  Future<void> pause() {
    operations.add('pause');
    return super.pause();
  }

  @override
  Future<void> stop() {
    operations.add('stop');
    return super.stop();
  }

  @override
  Future<void> seek(Duration position) {
    operations.add('seek');
    return super.seek(position);
  }

  @override
  Future<void> setVolume(double volume) {
    operations.add('volume');
    return super.setVolume(volume);
  }

  @override
  Future<void> setMuted(bool muted) {
    operations.add('muted');
    return super.setMuted(muted);
  }

  @override
  Future<List<AudioOutputDeviceInfo>> listAudioDevices() {
    operations.add('devices');
    return super.listAudioDevices();
  }

  @override
  Future<void> setAudioDevice(String deviceId) {
    operations.add('device:$deviceId');
    return super.setAudioDevice(deviceId);
  }
}

final _panel = find.byKey(const ValueKey('system-media-health-panel'));
final _message = find.byKey(const ValueKey('system-media-health-message'));
final _progress = find.byKey(const ValueKey('system-media-health-progress'));
final _reconnect = find.byKey(const ValueKey('system-media-reconnect'));
final _republish = find.byKey(const ValueKey('system-media-republish'));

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
  for (var attempt = 0; attempt < 300 && !done; attempt++) {
    await tester.pump(const Duration(milliseconds: 16));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 1)),
    );
  }
  expect(done, isTrue, reason: 'System-media settings operation did not drain');
  if (failure != null) Error.throwWithStackTrace(failure!, trace!);
}

void _viewport(WidgetTester tester, Size size) {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

void main() {
  var captureFontsLoaded = false;

  Future<void> loadCaptureFonts(WidgetTester tester) async {
    if (captureFontsLoaded ||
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
        captureFontsLoaded = true;
      }
    });
  }

  Widget host(AppDependencies deps, {bool light = false, GlobalKey? boundary}) {
    final base = light ? AppTheme.light : AppTheme.dark;
    return RepaintBoundary(
      key: boundary,
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: captureFontsLoaded
            ? base.copyWith(
                textTheme: base.textTheme.apply(fontFamily: 'Microsoft YaHei'),
              )
            : base,
        localizationsDelegates: GlobalMaterialLocalizations.delegates,
        supportedLocales: const [Locale('zh', 'CN')],
        locale: const Locale('zh', 'CN'),
        home: Scaffold(
          body: SettingsPage(
            themeMode: light ? ThemeMode.light : ThemeMode.dark,
            onThemeModeChanged: (_) {},
            authSession: deps.authSession,
            open115Gateway: deps.open115Gateway,
            libraryController: deps.libraryController,
            playbackCoordinator: deps.playbackCoordinator,
            preferences: deps.preferences,
            crossfade: deps.crossfade,
          ),
        ),
      ),
    );
  }

  Future<AppDependencies> mount(
    WidgetTester tester,
    SystemMediaSession session, {
    _Engine? engine,
    bool light = false,
    GlobalKey? boundary,
  }) async {
    SharedPreferences.setMockInitialValues({});
    final preferences = (await tester.runAsync(AppPreferences.load))!;
    final deps = AppDependencies.createInMemory(
      preferences: preferences,
      playbackEngine: engine ?? _Engine(),
      mediaSession: session,
    );
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      await _drain(tester, deps.dispose);
    });
    await tester.pumpWidget(host(deps, light: light, boundary: boundary));
    await tester.pumpAndSettle();
    await Scrollable.ensureVisible(
      tester.element(find.text('音频输出')),
      alignment: 0.04,
    );
    await tester.pumpAndSettle();
    return deps;
  }

  Future<void> capture(
    WidgetTester tester,
    GlobalKey boundary,
    String name,
  ) async {
    final destination = Platform.environment['TUNEBERTH_CAPTURE_DIR'];
    if (destination == null) return;
    await tester.pump(const Duration(milliseconds: 80));
    final render =
        boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    await tester.runAsync(() async {
      final image = await render.toImage(pixelRatio: 1);
      try {
        final data = await image.toByteData(format: ui.ImageByteFormat.png);
        final file = File('$destination/system-media-$name.png');
        await file.parent.create(recursive: true);
        await file.writeAsBytes(data!.buffer.asUint8List());
      } finally {
        image.dispose();
      }
    });
  }

  void expectPanelFits(WidgetTester tester, double width) {
    expect(_panel, findsOneWidget);
    for (final finder in [_panel, _message, _reconnect, _republish]) {
      if (finder.evaluate().isEmpty) continue;
      final rect = tester.getRect(finder);
      expect(rect.left, greaterThanOrEqualTo(0));
      expect(rect.right, lessThanOrEqualTo(width));
      expect(rect.top, greaterThanOrEqualTo(0));
      expect(rect.bottom, lessThanOrEqualTo(844));
    }
    expect(tester.takeException(), isNull);
  }

  testWidgets('sessions without diagnostics leave no system-media section', (
    tester,
  ) async {
    _viewport(tester, const Size(390, 844));
    await mount(tester, const NoopSystemMediaSession());
    expect(_panel, findsNothing);
    expect(find.text('系统媒体控制'), findsNothing);
    expect(_reconnect, findsNothing);
    expect(_republish, findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('closed diagnostics hide the section after a health update', (
    tester,
  ) async {
    _viewport(tester, const Size(390, 844));
    final session = _Session();
    await mount(tester, session);
    expect(_panel, findsOneWidget);
    session.emit(
      const SystemMediaHealth(
        status: SystemMediaStatus.closed,
        message: '系统媒体控制已关闭',
        canReconnect: true,
        canRepublish: true,
      ),
    );
    await tester.pumpAndSettle();
    expect(_panel, findsNothing);
    expect(find.text('系统媒体控制'), findsNothing);
    expect(_reconnect, findsNothing);
    expect(_republish, findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('unconfirmed Windows state only offers to resend information', (
    tester,
  ) async {
    _viewport(tester, const Size(390, 844));
    final session = _Session();
    final engine = _Engine();
    await mount(tester, session, engine: engine);
    final before = List.of(engine.operations);
    expect(tester.widget<Text>(_message).data, _unconfirmed.message);
    expect(_reconnect, findsNothing);
    expect(_republish, findsOneWidget);
    expect(find.textContaining('已连接'), findsNothing);
    expect(
      find.descendant(
        of: _panel,
        matching: find.byIcon(Icons.check_circle_outline),
      ),
      findsNothing,
    );
    await tester.tap(_republish);
    await tester.pumpAndSettle();
    expect(session.republishCalls, 1);
    expect(session.reconnectCalls, 0);
    expect(tester.widget<Text>(_message).data, _unconfirmed.message);
    expect(engine.operations, before);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'reconnect uses diagnostics and leaves audio playback untouched',
    (tester) async {
      _viewport(tester, const Size(1280, 844));
      final session = _Session(_degraded);
      final engine = _Engine();
      await mount(tester, session, engine: engine);
      final before = List.of(engine.operations);
      expect(tester.widget<Text>(_message).data, _degraded.message);
      expect(_republish, findsNothing);
      session.onReconnect = () async => session.emit(_ready);
      await tester.tap(_reconnect);
      await tester.pumpAndSettle();
      expect(session.reconnectCalls, 1);
      expect(session.republishCalls, 0);
      expect(tester.widget<Text>(_message).data, _ready.message);
      expect(_reconnect, findsNothing);
      expect(_republish, findsNothing);
      expect(engine.operations, before);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'restart-required state explains recovery without invented actions',
    (tester) async {
      _viewport(tester, const Size(390, 844));
      final session = _Session(_restartRequired);
      await mount(tester, session);
      expect(tester.widget<Text>(_message).data, _restartRequired.message);
      expect(_reconnect, findsNothing);
      expect(_republish, findsNothing);
      expect(_progress, findsNothing);
      expect(session.reconnectCalls, 0);
      expect(session.republishCalls, 0);
      expect(tester.takeException(), isNull);
    },
  );

  for (final status in [
    SystemMediaStatus.initializing,
    SystemMediaStatus.reconnecting,
  ]) {
    testWidgets('$status disables every offered recovery action', (
      tester,
    ) async {
      _viewport(tester, const Size(390, 844));
      final session = _Session();
      await mount(tester, session);
      session.emit(
        SystemMediaHealth(
          status: status,
          message: '正在更新系统媒体控制，请稍候…',
          canReconnect: true,
          canRepublish: true,
        ),
      );
      await tester.pump();
      expect(_progress, findsOneWidget);
      expect(tester.widget<OutlinedButton>(_reconnect).onPressed, isNull);
      expect(tester.widget<OutlinedButton>(_republish).onPressed, isNull);
      expect(session.reconnectCalls, 0);
      expect(session.republishCalls, 0);
      session.emit(_unconfirmed);
      await tester.pumpAndSettle();
      expect(_progress, findsNothing);
      expect(tester.widget<OutlinedButton>(_republish).onPressed, isNotNull);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets(
    'pending resend prevents duplicate or competing recovery actions',
    (tester) async {
      _viewport(tester, const Size(390, 844));
      final session = _Session(
        const SystemMediaHealth(
          status: SystemMediaStatus.unconfirmed,
          message: '系统媒体状态尚未确认，可重新连接或重新发送信息。',
          canReconnect: true,
          canRepublish: true,
        ),
      );
      final engine = _Engine();
      await mount(tester, session, engine: engine);
      final before = List.of(engine.operations);
      final entered = Completer<void>();
      final release = Completer<void>();
      session.onRepublish = () async {
        entered.complete();
        await release.future;
      };
      try {
        await tester.tap(_republish);
        await _drain(tester, () => entered.future);
        expect(_progress, findsOneWidget);
        expect(tester.widget<OutlinedButton>(_republish).onPressed, isNull);
        expect(tester.widget<OutlinedButton>(_reconnect).onPressed, isNull);
        expect(session.republishCalls, 1);
        expect(session.reconnectCalls, 0);
        release.complete();
        await tester.pumpAndSettle();
        expect(_progress, findsNothing);
        expect(tester.widget<OutlinedButton>(_republish).onPressed, isNotNull);
        expect(engine.operations, before);
        expect(tester.takeException(), isNull);
      } finally {
        if (!release.isCompleted) release.complete();
      }
    },
  );

  testWidgets(
    'failed recovery displays only the diagnostic message and can retry',
    (tester) async {
      _viewport(tester, const Size(390, 844));
      final session = _Session(_degraded);
      final engine = _Engine();
      await mount(tester, session, engine: engine);
      final before = List.of(engine.operations);
      session.onReconnect = () async {
        session.emit(_degraded);
        throw StateError('private native path and error details');
      };
      await tester.tap(_reconnect);
      await tester.pumpAndSettle();
      expect(tester.widget<Text>(_message).data, _degraded.message);
      expect(find.textContaining('private native'), findsNothing);
      expect(_progress, findsNothing);
      expect(tester.widget<OutlinedButton>(_reconnect).onPressed, isNotNull);
      session.onReconnect = () async => session.emit(_ready);
      await tester.tap(_reconnect);
      await tester.pumpAndSettle();
      expect(session.reconnectCalls, 2);
      expect(tester.widget<Text>(_message).data, _ready.message);
      expect(engine.operations, before);
      expect(tester.takeException(), isNull);
    },
  );

  for (final width in [390.0, 1280.0]) {
    for (final light in [false, true]) {
      testWidgets(
        'system-media states fit $width ${light ? 'light' : 'dark'}',
        (tester) async {
          _viewport(tester, Size(width, 844));
          await loadCaptureFonts(tester);
          final session = _Session();
          final boundary = GlobalKey();
          await mount(tester, session, light: light, boundary: boundary);
          final name = '${width.toInt()}-${light ? 'light' : 'dark'}';
          expectPanelFits(tester, width);
          await capture(tester, boundary, '$name-unconfirmed');
          session.emit(_degraded);
          await tester.pumpAndSettle();
          expectPanelFits(tester, width);
          await capture(tester, boundary, '$name-degraded');
          session.emit(
            const SystemMediaHealth(
              status: SystemMediaStatus.reconnecting,
              message: '正在重新连接系统媒体控制…',
              canReconnect: true,
            ),
          );
          await tester.pump();
          expectPanelFits(tester, width);
          expect(_progress, findsOneWidget);
          await capture(tester, boundary, '$name-reconnecting');
          session.emit(_ready);
          await tester.pumpAndSettle();
          expectPanelFits(tester, width);
          await capture(tester, boundary, '$name-ready');
          session.emit(_restartRequired);
          await tester.pumpAndSettle();
          expectPanelFits(tester, width);
          await capture(tester, boundary, '$name-restart-required');
        },
      );
    }
  }
}
