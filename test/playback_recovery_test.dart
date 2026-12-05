import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/app/app_theme.dart';
import 'package:tuneberth/core/auth/auth_session.dart';
import 'package:tuneberth/core/auth/token_store.dart';
import 'package:tuneberth/core/network/open115_client.dart';
import 'package:tuneberth/core/network/open115_exception.dart';
import 'package:tuneberth/core/network/open115_gateway.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/playback/domain/playback_engine.dart';
import 'package:tuneberth/features/playback/domain/playback_failure.dart';
import 'package:tuneberth/features/playback/domain/playback_source.dart';
import 'package:tuneberth/features/playback/presentation/playback_coordinator.dart';
import 'package:tuneberth/features/playback/presentation/playback_failure_notice.dart';

import 'playback_session_and_queue_test.dart' show SessionTestEngine;

class _Gateway extends Open115Gateway {
  _Gateway(AuthSession auth, Open115Client client)
    : super(authSession: auth, client: client);

  int resolutions = 0;
  int refreshes = 0;
  Object? failure;

  @override
  Future<PlaybackSource> resolvePlayback(
    String trackId, {
    String? pickCode,
    bool forceRefresh = false,
  }) async {
    resolutions++;
    if (forceRefresh) refreshes++;
    final error = failure;
    if (error != null) throw error;
    return PlaybackSource(
      trackId: trackId,
      uri: Uri.parse('https://example.invalid/audio?token=do-not-show'),
    );
  }
}

const _track = MusicTrack(
  id: '115:recovery',
  sourceId: 'recovery',
  sourceType: MusicSourceType.cloud115,
  title: 'Recovery test',
  duration: Duration(minutes: 3),
);

void main() {
  late Open115Client client;
  late AuthSession auth;
  late _Gateway gateway;
  late SessionTestEngine engine;
  late PlaybackCoordinator playback;

  setUp(() {
    client = Open115Client();
    auth = AuthSession(tokenStore: InMemoryTokenStore(), client: client);
    gateway = _Gateway(auth, client);
    engine = SessionTestEngine();
    playback = PlaybackCoordinator(engine: engine, cloudGateway: gateway);
  });

  tearDown(() async {
    await playback.close();
    await engine.dispose();
    gateway.dispose();
    auth.dispose();
    client.dispose();
  });

  Future<void> settle() => Future<void>.delayed(Duration.zero);

  test('expired media source refreshes once at the precise position', () async {
    await playback.playQueue([_track]);
    engine.emit(engine.current.copyWith(position: const Duration(seconds: 47)));
    await settle();
    engine.emit(
      engine.current.copyWith(
        status: PlaybackStatus.error,
        errorMessage: 'HTTP error 403 Forbidden https://host/?token=secret',
      ),
    );
    await settle();
    expect(gateway.refreshes, 1);
    expect(engine.loads.last, const Duration(seconds: 47));
    expect(playback.isPlaying, isTrue);
    engine.emit(
      engine.current.copyWith(
        status: PlaybackStatus.error,
        errorMessage: 'HTTP error 403 Forbidden https://host/?token=secret',
      ),
    );
    await settle();
    expect(gateway.refreshes, 1);
    expect(playback.status, PlaybackStatus.error);
    expect(playback.playbackFailure?.kind, PlaybackFailureKind.network);
    expect(playback.errorMessage, isNot(contains('secret')));
  });

  test(
    'decoder failure stays actionable without refreshing cloud URLs',
    () async {
      await playback.playQueue([_track]);
      engine.emit(
        engine.current.copyWith(
          status: PlaybackStatus.error,
          position: const Duration(seconds: 19),
          errorMessage:
              'Failed to initialize decoder: https://host/?token=secret',
        ),
      );
      await settle();
      expect(playback.status, PlaybackStatus.error);
      expect(playback.playbackFailure?.kind, PlaybackFailureKind.decoder);
      expect(gateway.resolutions, 1);
      expect(gateway.refreshes, 0);
      expect(playback.errorMessage, isNot(contains('secret')));
      await playback.play();
      await settle();
      expect(engine.loads.last, const Duration(seconds: 19));
      expect(playback.isPlaying, isTrue);
      expect(playback.playbackFailure, isNull);
      expect(playback.errorMessage, isNull);
    },
  );

  test(
    'account authorization error exposes settings recovery and can recover',
    () async {
      gateway.failure = const Open115Exception(
        kind: Open115ErrorKind.authExpired,
        message: 'raw access_token=never-display',
      );
      await playback.playQueue([_track]);
      expect(
        playback.playbackFailure?.kind,
        PlaybackFailureKind.authentication,
      );
      expect(playback.playbackFailure?.requiresSettings, isTrue);
      expect(playback.errorMessage, isNot(contains('never-display')));
      expect(engine.loads, isEmpty);
      gateway.failure = null;
      await playback.play();
      await settle();
      expect(playback.isPlaying, isTrue);
      expect(playback.playbackFailure, isNull);
    },
  );

  test(
    'stop clears failure details and anonymous failures are classified',
    () async {
      await playback.playQueue([_track]);
      engine.emit(
        PlaybackState(status: PlaybackStatus.error, trackId: _track.id),
      );
      await settle();
      expect(playback.playbackFailure?.kind, PlaybackFailureKind.unknown);
      await playback.stop();
      expect(playback.playbackFailure, isNull);
      expect(playback.errorMessage, isNull);
    },
  );

  for (final width in [390.0, 1280.0]) {
    testWidgets('recovery controls fit $width and execute their actual actions', (
      tester,
    ) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = Size(width, 844);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      var retries = 0;
      var settings = 0;
      var skips = 0;
      final output = Platform.environment['TUNEBERTH_CAPTURE_DIR'];
      if (output != null) {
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
      for (final light in [false, true]) {
        final boundary = GlobalKey();
        final base = light ? AppTheme.light : AppTheme.dark;
        await tester.pumpWidget(
          RepaintBoundary(
            key: boundary,
            child: MaterialApp(
              debugShowCheckedModeBanner: false,
              theme: output == null
                  ? base
                  : base.copyWith(
                      textTheme: base.textTheme.apply(
                        fontFamily: 'Microsoft YaHei',
                      ),
                    ),
              home: Scaffold(
                body: Padding(
                  padding: const EdgeInsets.all(20),
                  child: PlaybackFailureNotice(
                    failure: const PlaybackFailure(
                      kind: PlaybackFailureKind.permission,
                      title: '无法读取音乐文件',
                      message: '文件的读取授权已失效，请在设置中重新授权音乐目录。',
                      canRetry: true,
                      requiresSettings: true,
                    ),
                    onRetry: () => retries++,
                    onManageSources: () => settings++,
                    onSkip: () => skips++,
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.tap(
          find.byKey(const ValueKey('playback-failure-settings')),
        );
        await tester.tap(find.byKey(const ValueKey('playback-failure-retry')));
        await tester.tap(find.byKey(const ValueKey('playback-failure-skip')));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        if (output != null) {
          final render =
              boundary.currentContext!.findRenderObject()!
                  as RenderRepaintBoundary;
          await tester.runAsync(() async {
            final image = await render.toImage(pixelRatio: 1);
            try {
              final bytes = await image.toByteData(
                format: ui.ImageByteFormat.png,
              );
              await Directory(output).create(recursive: true);
              await File(
                '$output/recovery-${width.toInt()}-${light ? 'light' : 'dark'}.png',
              ).writeAsBytes(bytes!.buffer.asUint8List());
            } finally {
              image.dispose();
            }
          });
        }
      }
      expect(settings, 2);
      expect(retries, 2);
      expect(skips, 2);
    });
  }
}
