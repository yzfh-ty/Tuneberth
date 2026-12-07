import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tuneberth/app/app_dependencies.dart';
import 'package:tuneberth/app/app_graph_environment.dart';
import 'package:tuneberth/app/app_process_services.dart';
import 'package:tuneberth/app/app_runtime_host.dart';
import 'package:tuneberth/app/app_theme.dart';
import 'package:tuneberth/core/backup/backup_archive.dart';
import 'package:tuneberth/core/network/cloud115_gateway.dart';
import 'package:tuneberth/core/storage/app_preferences.dart';
import 'package:tuneberth/core/storage/music_database.dart';
import 'package:tuneberth/core/storage/music_database_snapshot.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/playback/data/media_kit_playback_engine.dart';
import 'package:tuneberth/features/playback/domain/playback_engine.dart';
import 'package:tuneberth/features/playback/domain/playback_session_snapshot.dart';
import 'package:tuneberth/features/playback/domain/system_media_session.dart';
import 'package:tuneberth/features/settings/presentation/backup_restore_page.dart';

const _confirm = ValueKey('backup-restore-confirm');
const _cancel = ValueKey('backup-restore-cancel');
const _retry = ValueKey('backup-restore-retry');
const _error = ValueKey('backup-restore-error');
const _existing = MusicTrack(
  id: 'local:existing',
  sourceId: 'existing',
  sourceType: MusicSourceType.local,
  title: 'Existing song',
  filePath: '/private/existing.flac',
  extension: 'flac',
);
const _incoming = MusicTrack(
  id: 'local:incoming',
  sourceId: 'incoming',
  sourceType: MusicSourceType.local,
  title: 'Incoming song',
  filePath: '/private/incoming.flac',
  extension: 'flac',
);

final class _Engine extends NoopPlaybackEngine {
  bool failVolume = false;
  int plays = 0;

  @override
  Future<void> setVolume(double volume) async {
    if (failVolume) throw StateError('private/token/path');
    await super.setVolume(volume);
  }

  @override
  Future<void> play() async {
    plays++;
    await super.play();
  }
}

final class _Media implements SystemMediaSession {
  bool failQueue = false;

  @override
  void bindControls(SystemMediaControls controls) {}
  @override
  Future<void> updateMetadata(MusicTrack? track) async {}
  @override
  Future<void> updateQueueMetadata(List<MusicTrack> tracks, int index) async {
    if (tracks.isNotEmpty && failQueue) {
      throw StateError('private/token/path');
    }
  }

  @override
  Future<void> updatePlaybackState(
    PlaybackState state, {
    bool canGoNext = false,
    bool canGoPrevious = false,
  }) async {}
  @override
  Future<void> dispose() async {}
}

final class _Gateway implements Cloud115Gateway {
  @override
  int get sessionEpoch => 0;
  @override
  void registerKnownTrack(MusicTrack track) {}
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Unexpected cloud request ${invocation.memberName}');
}

final class _Fixture {
  late Directory directory;
  late String databasePath;
  late MusicDatabase observer;
  late AppPreferences preferences;
  late AppRuntimeHost runtime;
  late Uint8List archive;
  final media = _Media();
  final connections = <MusicDatabase>[];
  final engines = <_Engine>[];
  Completer<void>? preferenceGate;
  Completer<void>? preferenceEntered;

  Future<void> initialize() async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    preferences = await AppPreferences.load();
    await preferences.setVolume(0.25);
    await preferences.setPlaybackSession(
      PlaybackSessionSnapshot(
        queueIds: [_incoming.id],
        currentIndex: 0,
        position: const Duration(seconds: 12),
      ),
    );
    archive = const BackupArchiveCodec().encode(
      BackupArchive(
        sourceLibraryId: '0123456789abcdef0123456789abcdef',
        createdAtMillis: DateTime(2026, 12, 7, 10, 30).millisecondsSinceEpoch,
        database: MusicDatabaseBackupSnapshot(
          catalogRevision: 1,
          localRevision: 0,
          tracks: const [
            BackupTrackRecord(track: _incoming, updatedAtMillis: 1),
          ],
          favorites: const [
            BackupFavoriteRecord(trackId: 'local:incoming', createdAtMillis: 1),
          ],
          playlists: const [],
          playlistItems: const [],
          history: const [
            BackupHistoryRecord(
              trackId: 'local:incoming',
              lastPositionMs: 12000,
              playCount: 2,
              lastPlayedAtMillis: 1,
            ),
          ],
          localRoots: const [],
          reservedIdentityIds: const {},
        ),
        preferences: await preferences.exportSnapshot(),
      ),
    );
    await preferences.setVolume(0.8);
    await preferences.setPlaybackSession(null);
    directory = await Directory.systemTemp.createTemp('tuneberth-restore-ui-');
    databasePath = p.join(directory.path, 'library.db');
    observer = await MusicDatabase.open(customPath: databasePath);
    await observer.upsertTracks([_existing]);
    final process = AppProcessServices(createMediaSession: () async => media);
    runtime = AppRuntimeHost(
      process: process,
      environment: AppGraphEnvironment(
        loadPreferences: () async {
          final gate = preferenceGate;
          if (gate != null) {
            preferenceEntered?.complete();
            await gate.future;
            preferenceGate = null;
          }
          return preferences;
        },
        openDatabase: openDatabase,
        supportDirectory: () async =>
            Directory(p.join(directory.path, 'support')),
        decorateGateway: (_) => _Gateway(),
        createAudio: (_) async {
          final engine = _Engine();
          engines.add(engine);
          return AppGraphAudio(engine: engine);
        },
      ),
      createGraph: (services) async => AppDependencies.createInMemory(
        database: await openDatabase(),
        preferences: preferences,
        mediaSession: await services.acquireMediaSession(),
      ),
    );
    await runtime.start();
  }

  Future<MusicDatabase> openDatabase() async {
    final connection = await MusicDatabase.open(customPath: databasePath);
    connections.add(connection);
    return connection;
  }

  Future<void> prepare() async {
    await runtime.prepareRestore(archive);
  }

  Future<void> close() async {
    media.failQueue = false;
    if (preferenceGate != null && !preferenceGate!.isCompleted) {
      preferenceGate!.complete();
    }
    await runtime.close();
    for (final connection in connections) {
      await connection.close();
    }
    await observer.close();
    await directory.delete(recursive: true);
  }
}

Future<void> _until(AppRuntimeHost runtime, bool Function() condition) {
  if (condition()) return Future.value();
  final completion = Completer<void>();
  void listener() {
    if (condition()) {
      runtime.removeListener(listener);
      completion.complete();
    }
  }

  runtime.addListener(listener);
  return completion.future.timeout(const Duration(seconds: 10));
}

void _closeAfterTest(WidgetTester tester, _Fixture fixture) {
  addTearDown(() async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(fixture.close);
  });
}

Future<void> _tapUntil(
  WidgetTester tester,
  _Fixture fixture,
  Key button,
  bool Function() condition,
) async {
  // Both the command and its waiter must originate in the real async zone.
  // Starting a SQLite-backed command from the fake widget zone and then
  // awaiting its existing Future inside runAsync leaves its continuations
  // parked until the fake zone is pumped again.
  await tester.runAsync(() async {
    final settled = _until(fixture.runtime, condition);
    await tester.tap(find.byKey(button));
    await settled;
  });
  await tester.pumpAndSettle();
}

Widget _host(
  _Fixture fixture, {
  ThemeData? theme,
  double textScale = 1,
  GlobalKey? boundary,
}) => RepaintBoundary(
  key: boundary,
  child: MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: Platform.environment['TUNEBERTH_RESTORE_SCREENSHOTS'] == '1'
        ? (theme ?? AppTheme.dark).copyWith(
            textTheme: (theme ?? AppTheme.dark).textTheme.apply(
              fontFamily: 'Microsoft YaHei',
            ),
          )
        : theme ?? AppTheme.dark,
    builder: (context, child) => MediaQuery(
      data: MediaQuery.of(context)
          .copyWith(textScaler: TextScaler.linear(textScale)),
      child: child!,
    ),
    home: BackupRestorePage(runtime: fixture.runtime),
  ),
);

Future<void> _capture(
  WidgetTester tester,
  GlobalKey boundaryKey,
  String name,
) async {
  if (Platform.environment['TUNEBERTH_RESTORE_SCREENSHOTS'] != '1') return;
  final boundary =
      boundaryKey.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  await tester.runAsync(() async {
    final image = await boundary.toImage(pixelRatio: 1);
    try {
      final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
      final directory = Directory('tmp/screenshots/backup-restore');
      await directory.create(recursive: true);
      await File(p.join(directory.path, '$name.png'))
          .writeAsBytes(bytes!.buffer.asUint8List());
    } finally {
      image.dispose();
    }
  });
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _Fixture fixture;

  setUpAll(() async {
    if (Platform.environment['TUNEBERTH_RESTORE_SCREENSHOTS'] != '1') return;
    await (FontLoader(
      'MaterialIcons',
    )..addFont(rootBundle.load('fonts/MaterialIcons-Regular.otf'))).load();
    final font = File('C:/Windows/Fonts/msyh.ttc');
    if (await font.exists()) {
      await (FontLoader('Microsoft YaHei')..addFont(
            Future.value(ByteData.sublistView(await font.readAsBytes())),
          ))
          .load();
    }
  });

  setUp(() => fixture = _Fixture());

  testWidgets(
    'final preview waits for explicit confirmation and returns a paused graph',
    (tester) async {
      await tester.runAsync(() async {
        await fixture.initialize();
        await fixture.prepare();
      });
      _closeAfterTest(tester, fixture);
      await tester.pumpWidget(_host(fixture));
      expect(find.text('确认恢复此备份'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('backup-restore-preview')),
        findsOneWidget,
      );
      expect(find.textContaining('2026-12-07 10:30'), findsOneWidget);
      expect(find.text('曲目'), findsOneWidget);
      expect(find.text('歌单'), findsOneWidget);
      expect(find.text('收藏'), findsOneWidget);
      expect(find.text('历史记录'), findsOneWidget);
      expect(find.text('队列条目'), findsOneWidget);
      expect(find.textContaining('重新关联当前设备或当前账号'), findsOneWidget);
      expect(find.text('恢复后保持暂停，点击播放后才会读取音频。'), findsOneWidget);
      expect(fixture.engines, isEmpty);
      expect(fixture.runtime.restoreReceipt, isNull);
      await _tapUntil(tester, fixture, _confirm, () => fixture.runtime.isReady);
      expect(fixture.runtime.restoreReceipt, isNotNull);
      expect(
        fixture.runtime.current.playbackCoordinator.status,
        PlaybackStatus.paused,
      );
      expect(fixture.preferences.volume, 0.25);
      expect(fixture.engines.single.plays, 0);
      expect(find.text('播放器已就绪'), findsOneWidget);
      expect(find.byKey(_confirm), findsNothing);
    },
  );

  testWidgets('cancel rebuilds current data without applying the archive', (
    tester,
  ) async {
    await tester.runAsync(() async {
      await fixture.initialize();
      await fixture.prepare();
    });
    _closeAfterTest(tester, fixture);
    await tester.pumpWidget(_host(fixture));
    await _tapUntil(tester, fixture, _cancel, () => fixture.runtime.isReady);
    expect(fixture.runtime.restoreReceipt, isNull);
    expect(fixture.preferences.volume, 0.8);
    expect(fixture.engines.single.plays, 0);
    await tester.runAsync(() async {
      expect((await fixture.observer.getBackupSnapshot()).tracks, hasLength(1));
    });
  });

  testWidgets(
    'an already applied archive explains that it will not merge twice',
    (tester) async {
      await tester.runAsync(() async {
        await fixture.initialize();
        await fixture.prepare();
        await fixture.runtime.confirmRestore();
        await fixture.preferences.setVolume(0.6);
        await fixture.prepare();
      });
      _closeAfterTest(tester, fixture);
      await tester.pumpWidget(_host(fixture));
      expect(find.text('此备份已恢复过，本次不会重复合并，也不会重新覆盖后续修改的设置。'), findsOneWidget);
      expect(find.byKey(_confirm), findsOneWidget);
      expect(find.byKey(_cancel), findsOneWidget);
      expect(fixture.preferences.volume, 0.6);
    },
  );

  testWidgets(
    'preparing shows accessible progress without early confirmation controls',
    (tester) async {
      late Future<void> preparing;
      await tester.runAsync(() async {
        await fixture.initialize();
        fixture.preferenceGate = Completer<void>();
        fixture.preferenceEntered = Completer<void>();
        preparing = fixture.prepare();
        await fixture.preferenceEntered!.future;
      });
      _closeAfterTest(tester, fixture);
      await tester.pumpWidget(_host(fixture));
      expect(find.text('正在准备最终预览'), findsOneWidget);
      expect(find.byType(LinearProgressIndicator), findsOneWidget);
      expect(find.byKey(_confirm), findsNothing);
      expect(find.byKey(_retry), findsNothing);
      expect(find.byKey(_cancel), findsNothing);
      final progress = tester.widget<LinearProgressIndicator>(
        find.byType(LinearProgressIndicator),
      );
      expect(progress.semanticsLabel, '正在准备最终预览');
      await tester.runAsync(() async {
        fixture.preferenceGate!.complete();
        await preparing;
      });
      await tester.pumpAndSettle();
      expect(find.byKey(_confirm), findsOneWidget);
    },
  );

  testWidgets(
    'failed activation keeps errors private and retries the same candidate',
    (tester) async {
      tester.view.physicalSize = const Size(375, 812);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.runAsync(() async {
        await fixture.initialize();
        await fixture.prepare();
      });
      _closeAfterTest(tester, fixture);
      fixture.media.failQueue = true;
      final boundary = GlobalKey();
      await tester.pumpWidget(_host(fixture, boundary: boundary));
      await _tapUntil(
        tester,
        fixture,
        _confirm,
        () => fixture.runtime.phase == AppRuntimePhase.restoreFailed,
      );
      expect(find.text('恢复暂未完成'), findsOneWidget);
      expect(find.byKey(_error), findsOneWidget);
      expect(find.textContaining('private'), findsNothing);
      expect(find.byKey(_cancel), findsNothing);
      expect(find.byKey(_confirm), findsNothing);
      expect(tester.takeException(), isNull);
      await _capture(tester, boundary, 'failure-375-dark');
      final engine = fixture.engines.single;
      fixture.media.failQueue = false;
      await _tapUntil(tester, fixture, _retry, () => fixture.runtime.isReady);
      expect(fixture.engines, [same(engine)]);
      expect(engine.plays, 0);
      expect(fixture.runtime.generation, 2);
    },
  );

  testWidgets(
    'stale destination returns to final preview and requires another explicit confirmation',
    (tester) async {
      await tester.runAsync(() async {
        await fixture.initialize();
        await fixture.prepare();
        await fixture.preferences.setVolume(0.6);
      });
      _closeAfterTest(tester, fixture);
      await tester.pumpWidget(_host(fixture));
      await _tapUntil(
        tester,
        fixture,
        _confirm,
        () =>
            fixture.runtime.phase ==
                AppRuntimePhase.awaitingRestoreConfirmation &&
            fixture.runtime.restoreFailure != null,
      );
      expect(find.text('恢复目标已变化，请重新确认最终预览'), findsOneWidget);
      expect(find.byKey(_confirm), findsOneWidget);
      expect(find.byKey(_cancel), findsOneWidget);
      expect(find.byKey(_retry), findsNothing);
      expect(fixture.runtime.restoreReceipt, isNull);
      expect(fixture.engines, isEmpty);
      await _tapUntil(tester, fixture, _confirm, () => fixture.runtime.isReady);
      expect(fixture.preferences.volume, 0.25);
      expect(fixture.runtime.restoreReceipt, isNotNull);
    },
  );

  for (final width in [375.0, 1280.0]) {
    for (final dark in [false, true]) {
      for (final textScale in [1.0, 1.5]) {
        testWidgets(
          'preview fits width $width ${dark ? 'dark' : 'light'} scale $textScale with reachable actions',
          (tester) async {
            tester.view.physicalSize = Size(width, 900);
            tester.view.devicePixelRatio = 1;
            addTearDown(tester.view.resetPhysicalSize);
            addTearDown(tester.view.resetDevicePixelRatio);
            await tester.runAsync(() async {
              await fixture.initialize();
              await fixture.prepare();
            });
            _closeAfterTest(tester, fixture);
            final boundary = GlobalKey();
            await tester.pumpWidget(
              _host(
                fixture,
                theme: dark ? AppTheme.dark : AppTheme.light,
                textScale: textScale,
                boundary: boundary,
              ),
            );
            await tester.pumpAndSettle();
            expect(tester.takeException(), isNull);
            final confirmRect = tester.getRect(find.byKey(_confirm));
            final cancelRect = tester.getRect(find.byKey(_cancel));
            expect(confirmRect.left, greaterThanOrEqualTo(0));
            expect(confirmRect.right, lessThanOrEqualTo(width));
            expect(confirmRect.height, greaterThanOrEqualTo(48));
            expect(cancelRect.bottom, lessThanOrEqualTo(900));
            expect(cancelRect.height, greaterThanOrEqualTo(48));
            await _capture(
              tester,
              boundary,
              'preview-${width.toInt()}-${dark ? 'dark' : 'light'}-$textScale',
            );
            await tester.drag(
              find.byKey(const ValueKey('backup-restore-content')),
              const Offset(0, -600),
            );
            await tester.pumpAndSettle();
            expect(tester.takeException(), isNull);
            expect(tester.getRect(find.byKey(_confirm)), confirmRect);
            expect(tester.getRect(find.byKey(_cancel)), cancelRect);
          },
        );
      }
    }
  }
}
