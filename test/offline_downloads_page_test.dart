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
import 'package:tuneberth/app/app_shell.dart';
import 'package:tuneberth/app/app_theme.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/library/presentation/library_page.dart';
import 'package:tuneberth/features/offline/data/offline_download_manager.dart';
import 'package:tuneberth/features/offline/domain/offline_download.dart';
import 'package:tuneberth/features/offline/domain/offline_download_projection.dart';
import 'package:tuneberth/features/offline/domain/offline_downloads.dart';
import 'package:tuneberth/features/offline/presentation/offline_downloads_page.dart';
import 'package:tuneberth/features/playback/domain/playback_engine.dart';
import 'package:tuneberth/features/playback/domain/playback_source.dart';

const _song = MusicTrack(
  id: '115:offline-ui',
  sourceId: 'offline-ui',
  sourceType: MusicSourceType.cloud115,
  title: '夜航 · 留给自己的音乐',
  artist: '听泊测试艺术家',
  album: '漫长旅途中的声音',
  extension: 'flac',
  fileSize: 4,
  duration: Duration(minutes: 4, seconds: 13),
);

Future<void> _tap(WidgetTester tester, Finder target) async {
  await tester.ensureVisible(target);
  await tester.pump();
  await tester.tap(target);
}

Future<void> _pumpUntil(WidgetTester tester, bool Function() predicate) async {
  for (var attempt = 0; attempt < 300 && !predicate(); attempt++) {
    await tester.pump(const Duration(milliseconds: 16));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 1)),
    );
  }
  expect(predicate(), isTrue, reason: 'offline UI action did not finish');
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
    Future.sync(action).then(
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

class _Engine implements PlaybackEngine {
  final _states = StreamController<PlaybackState>.broadcast();
  PlaybackState state = const PlaybackState(status: PlaybackStatus.idle);
  int stops = 0;
  void emit(PlaybackState value) {
    state = value;
    _states.add(value);
  }

  @override
  Stream<PlaybackState> get states => _states.stream;
  @override
  Future<void> load(
    PlaybackSource source, {
    Duration position = Duration.zero,
  }) async => emit(
    PlaybackState(
      status: PlaybackStatus.paused,
      trackId: source.trackId,
      position: position,
    ),
  );
  @override
  Future<void> play() async =>
      emit(state.copyWith(status: PlaybackStatus.playing));
  @override
  Future<void> pause() async =>
      emit(state.copyWith(status: PlaybackStatus.paused));
  @override
  Future<void> seek(Duration position) async =>
      emit(state.copyWith(position: position));
  @override
  Future<void> stop() async {
    stops++;
    emit(const PlaybackState(status: PlaybackStatus.idle));
  }

  @override
  Future<void> setVolume(double volume) async {}
  @override
  Future<void> setMuted(bool muted) async {}
  @override
  Future<void> setAudioDevice(String deviceId) async {}
  @override
  Future<List<AudioOutputDeviceInfo>> listAudioDevices() async => [];
  @override
  Future<void> dispose() => _states.close();
}

class _SnapshotDownloads extends OfflineDownloadManager {
  _SnapshotDownloads(List<OfflineDownload> entries)
    : _entries = List.unmodifiable(entries),
      super(
        directory: Directory.systemTemp,
        accountId: () => 'snapshot',
        sessionEpoch: () => 0,
        resolveSource: (track, _) async => PlaybackSource(
          trackId: track.id,
          uri: Uri.file('/unopened-fixture'),
        ),
      );

  List<OfflineDownload> _entries;
  OfflineConnectionState _fixtureConnection = OfflineConnectionState.ready;

  // Snapshot fixtures represent an already connected runtime. They never read
  // the real system-temp manifest or start a second download owner.
  @override
  OfflineConnectionState get connectionState =>
      super.connectionState == OfflineConnectionState.closed
      ? OfflineConnectionState.closed
      : _fixtureConnection;

  void publishConnection(OfflineConnectionState connection) {
    _fixtureConnection = connection;
    notifyListeners();
  }

  @override
  List<OfflineDownload> get entries => _entries;

  void publish(List<OfflineDownload> entries) {
    _entries = List.unmodifiable(entries);
    notifyListeners();
  }
}

class _InteractiveDownloads extends _SnapshotDownloads {
  _InteractiveDownloads(super.entries);

  final calls = <String>[];
  Completer<void>? pauseGate;
  Completer<void>? resumeGate;
  bool failResume = false;
  bool leavePausedOnResume = false;

  void _setStatus(String id, OfflineDownloadStatus status) => publish([
    for (final entry in entries)
      entry.id == id ? entry.copyWith(status: status) : entry,
  ]);

  @override
  OfflineDownload? entryFor(MusicTrack track) {
    for (final entry in entries) {
      if (entry.track.id == track.id || entry.localTrack.id == track.id) {
        return entry;
      }
    }
    return null;
  }

  @override
  Future<void> pause(String id) async {
    calls.add('pause:$id');
    await pauseGate?.future;
    _setStatus(id, OfflineDownloadStatus.paused);
  }

  @override
  Future<void> resume(String id) async {
    calls.add('resume:$id');
    await resumeGate?.future;
    if (failResume) throw StateError('private account and storage details');
    if (leavePausedOnResume) return;
    _setStatus(id, OfflineDownloadStatus.queued);
  }

  @override
  Future<void> cancel(String id) async {
    calls.add('cancel:$id');
    _setStatus(id, OfflineDownloadStatus.cancelled);
  }

  @override
  Future<void> remove(String id) async {
    calls.add('remove:$id');
    publish(entries.where((entry) => entry.id != id).toList());
  }
}

void main() {
  var captureFontLoaded = false;
  late Directory directory;
  late OfflineDownloadManager downloads;
  late AppDependencies deps;
  late _Engine engine;
  var failTransfers = false;
  final heldSources = <String, Completer<PlaybackSource>>{};
  final transferStreams = <String, StreamController<List<int>>>{};

  Future<void> initialize(WidgetTester tester) async {
    await tester.runAsync(() async {
      directory = await Directory.systemTemp.createTemp(
        'tuneberth-offline-ui-',
      );
      if (Platform.environment['TUNEBERTH_CAPTURE_DIR'] != null &&
          !captureFontLoaded) {
        final icons = FontLoader('MaterialIcons')
          ..addFont(rootBundle.load('fonts/MaterialIcons-Regular.otf'));
        await icons.load();
        final font = File('C:/Windows/Fonts/msyh.ttc');
        if (await font.exists()) {
          final bytes = await font.readAsBytes();
          final loader = FontLoader('Microsoft YaHei')
            ..addFont(Future.value(ByteData.sublistView(bytes)));
          await loader.load();
          captureFontLoaded = true;
        }
      }
    });
    failTransfers = false;
    heldSources.clear();
    transferStreams.clear();
    engine = _Engine();
    downloads = OfflineDownloadManager(
      directory: directory,
      accountId: () => 'ui-test-account',
      sessionEpoch: () => 0,
      resolveSource: (track, _) async =>
          await heldSources[track.id]?.future ??
          PlaybackSource(
            trackId: track.id,
            uri: Uri.https('offline.invalid', '/${track.id}'),
          ),
      clientFactory: () => MockClient.streaming((request, _) async {
        if (failTransfers) {
          return http.StreamedResponse(const Stream.empty(), 500);
        }
        final stream = transferStreams[request.url.pathSegments.last];
        return http.StreamedResponse(
          stream?.stream ?? Stream.value([1, 2, 3, 4]),
          200,
          contentLength: 4,
          headers: {'content-type': 'audio/flac'},
        );
      }),
      onCompletedTracksChanged: (tracks) =>
          deps.libraryController.syncOfflineTracks(tracks),
    );
    deps = AppDependencies.createInMemory(
      playbackEngine: engine,
      offlineDownloads: downloads,
    );
    await _drainAction(tester, downloads.initialize);
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      await _drainAction(tester, deps.dispose);
      for (final entry in heldSources.entries) {
        if (!entry.value.isCompleted) {
          entry.value.complete(
            PlaybackSource(
              trackId: entry.key,
              uri: Uri.https('offline.invalid', '/released'),
            ),
          );
        }
      }
      await tester.pump();
      for (final controller in transferStreams.values) {
        await controller.close();
      }
      await tester.runAsync(() => directory.delete(recursive: true));
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });
  }

  Widget host(Widget child, {bool light = false}) {
    final baseTheme = light ? AppTheme.light : AppTheme.dark;
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: captureFontLoaded
          ? baseTheme.copyWith(
              textTheme: baseTheme.textTheme.apply(
                fontFamily: 'Microsoft YaHei',
              ),
              primaryTextTheme: baseTheme.primaryTextTheme.apply(
                fontFamily: 'Microsoft YaHei',
              ),
            )
          : baseTheme,
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      supportedLocales: const [Locale('zh', 'CN')],
      locale: const Locale('zh', 'CN'),
      home: Scaffold(body: child),
    );
  }

  OfflineDownloadsPage page({
    bool compact = true,
    VoidCallback? onBrowse,
    OfflineDownloadManager? source,
  }) => OfflineDownloadsPage(
    downloads: source ?? deps.offlineDownloads,
    playbackCoordinator: deps.playbackCoordinator,
    libraryController: deps.libraryController,
    onBrowseLibrary: onBrowse ?? () {},
    compact: compact,
  );

  Future<void> choose(WidgetTester tester, String key, String label) async {
    await _tap(tester, find.byKey(ValueKey(key)));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    await _tap(tester, find.text(label).last);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
  }

  Future<void> capture(
    WidgetTester tester,
    GlobalKey boundary,
    Size size, {
    bool light = false,
    String? state,
  }) async {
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
        final name = state == null
            ? 'offline-${size.width.toInt()}${light ? '-light' : ''}'
            : 'offline-pause-${size.width.toInt()}-${light ? 'light' : 'dark'}-$state';
        await File('$destination/$name.png')
            .writeAsBytes(data!.buffer.asUint8List());
      } finally {
        image.dispose();
      }
    });
  }

  Future<void> releaseHeldSources(WidgetTester tester) async {
    await _drainAction(tester, () async {
      for (final entry in downloads.entries.where((item) => item.isActive)) {
        await downloads.cancel(entry.id);
      }
    });
    for (final entry in heldSources.entries) {
      if (!entry.value.isCompleted) {
        entry.value.complete(
          PlaybackSource(
            trackId: entry.key,
            uri: Uri.https('offline.invalid', '/released'),
          ),
        );
      }
    }
    await tester.pump();
    await _drainAction(tester, downloads.waitForIdle);
    await tester.pump();
  }

  void cleanupSnapshot(WidgetTester tester, _SnapshotDownloads snapshot) {
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      await _drainAction(tester, snapshot.close);
    });
  }

  OfflineDownload snapshotEntry(
    String id, {
    OfflineDownloadStatus status = OfflineDownloadStatus.paused,
    int received = 2,
    int total = 4,
    String title = '暂停之后，仍可继续的旅途',
  }) => OfflineDownload(
    id: id,
    accountId: 'snapshot',
    track: _song.copyWith(id: '115:$id', sourceId: id, title: title),
    status: status,
    filePath: '/unopened/$id.flac',
    receivedBytes: received,
    totalBytes: total,
    errorMessage: status == OfflineDownloadStatus.failed
        ? '下载未完成，请检查网络后重试'
        : null,
  );

  testWidgets(
    'pause stops a pending transfer and continue finishes the same job',
    (tester) async {
      await initialize(tester);
      final source = Completer<PlaybackSource>();
      heldSources[_song.id] = source;
      await _drainAction(tester, () => downloads.enqueue(_song));
      final id = downloads.entries.single.id;
      await tester.pumpWidget(host(page()));
      await tester.pump();
      await _tap(tester, find.byKey(ValueKey('pause-download-$id')));
      await _pumpUntil(tester, () => downloads.entries.single.isPaused);
      await _drainAction(tester, downloads.waitForIdle);
      expect(find.textContaining('已暂停'), findsOneWidget);
      expect(find.byKey(ValueKey('resume-download-$id')), findsOneWidget);
      expect(find.byKey(ValueKey('retry-download-$id')), findsNothing);
      expect(downloads.hasActiveDownloads, isFalse);
      heldSources.remove(_song.id);
      source.complete(
        PlaybackSource(
          trackId: _song.id,
          uri: Uri.https('offline.invalid', '/retired'),
        ),
      );
      await _tap(tester, find.byKey(ValueKey('resume-download-$id')));
      await _pumpUntil(tester, () => downloads.entries.single.isComplete);
      await _drainAction(tester, downloads.waitForIdle);
      expect(downloads.entries.single.id, id);
      expect(downloads.entries, hasLength(1));
      expect(find.byKey(ValueKey('resume-download-$id')), findsNothing);
      expect(find.textContaining('已离线 1 首'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('paused filtering follows a queued job through explicit resume', (
    tester,
  ) async {
    await initialize(tester);
    heldSources[_song.id] = Completer<PlaybackSource>();
    final queued = _song.copyWith(
      id: '115:pause-queued',
      sourceId: 'pause-queued',
      title: '等待出发的第二首歌',
    );
    heldSources[queued.id] = Completer<PlaybackSource>();
    await _drainAction(
      tester,
      () => downloads.enqueueBatch([_song, queued]).then((_) {}),
    );
    final id = downloads.entryFor(queued)!.id;
    await tester.pumpWidget(host(page()));
    await tester.pump();
    await _tap(tester, find.byKey(ValueKey('pause-download-$id')));
    await _pumpUntil(tester, () => downloads.entryFor(queued)!.isPaused);
    final resumeButton = find.byKey(ValueKey('resume-download-$id'));
    // Paused is published before its durable commit releases the UI action.
    // Waiting for all downloads would also wait on the held first song.
    await _pumpUntil(
      tester,
      () => tester.widget<IconButton>(resumeButton).onPressed != null,
    );
    await choose(tester, 'offline-status-filter', '已暂停');
    expect(find.byKey(ValueKey('download-$id')), findsOneWidget);
    expect(
      find.byKey(ValueKey('download-${downloads.entryFor(_song)!.id}')),
      findsNothing,
    );
    expect(tester.widget<IconButton>(resumeButton).onPressed, isNotNull);
    await _tap(tester, resumeButton);
    // Admission changes the model before persistence publishes its snapshot.
    // Observe the filtered UI as well as the manager's in-memory status.
    await _pumpUntil(
      tester,
      () =>
          downloads.entryFor(queued)!.isActive &&
          tester.any(find.text('离线列表中没有匹配的歌曲')),
    );
    expect(find.text('离线列表中没有匹配的歌曲'), findsOneWidget);
    await choose(tester, 'offline-status-filter', '进行中');
    expect(find.byKey(ValueKey('pause-download-$id')), findsOneWidget);
    expect(find.byKey(ValueKey('resume-download-$id')), findsNothing);
    expect(tester.takeException(), isNull);
    await releaseHeldSources(tester);
  });

  testWidgets('paused jobs offer cancel and confirmed removal in their menu', (
    tester,
  ) async {
    await initialize(tester);
    final snapshot = _InteractiveDownloads([
      snapshotEntry('cancel-paused'),
      snapshotEntry('remove-paused', title: '稍后再下载的另一首歌'),
    ]);
    cleanupSnapshot(tester, snapshot);
    await tester.pumpWidget(host(page(source: snapshot)));
    await tester.pumpAndSettle();
    await _tap(
      tester,
      find.byKey(const ValueKey('paused-download-actions-cancel-paused')),
    );
    await tester.pumpAndSettle();
    await _tap(
      tester,
      find.byKey(const ValueKey('cancel-download-cancel-paused')),
    );
    await tester.pumpAndSettle();
    expect(snapshot.entries.first.status, OfflineDownloadStatus.cancelled);
    expect(
      find.byKey(const ValueKey('retry-download-cancel-paused')),
      findsOneWidget,
    );
    await _tap(
      tester,
      find.byKey(const ValueKey('paused-download-actions-remove-paused')),
    );
    await tester.pumpAndSettle();
    await _tap(
      tester,
      find.byKey(const ValueKey('remove-download-remove-paused')),
    );
    await tester.pumpAndSettle();
    expect(find.text('移除下载记录？'), findsOneWidget);
    expect(snapshot.entries, hasLength(2));
    await _tap(tester, find.byKey(const ValueKey('confirm-remove-download')));
    await tester.pumpAndSettle();
    expect(snapshot.calls, ['cancel:cancel-paused', 'remove:remove-paused']);
    expect(snapshot.entries, hasLength(1));
    expect(tester.takeException(), isNull);
  });

  for (final pausing in [true, false]) {
    testWidgets(
      '${pausing ? 'pause' : 'continue'} disables competing actions until it completes',
      (tester) async {
        await initialize(tester);
        final snapshot = _InteractiveDownloads([
          snapshotEntry(
            'pending',
            status: pausing
                ? OfflineDownloadStatus.downloading
                : OfflineDownloadStatus.paused,
          ),
        ]);
        cleanupSnapshot(tester, snapshot);
        final release = Completer<void>();
        if (pausing) {
          snapshot.pauseGate = release;
        } else {
          snapshot.resumeGate = release;
        }
        await tester.pumpWidget(host(page(source: snapshot)));
        await tester.pump();
        final actionKey = '${pausing ? 'pause' : 'resume'}-download-pending';
        try {
          await _tap(tester, find.byKey(ValueKey(actionKey)));
          await _pumpUntil(tester, () => snapshot.calls.isNotEmpty);
          expect(
            tester
                .widget<IconButton>(find.byKey(ValueKey(actionKey)))
                .onPressed,
            isNull,
          );
          if (pausing) {
            expect(
              tester
                  .widget<IconButton>(
                    find.byKey(const ValueKey('cancel-download-pending')),
                  )
                  .onPressed,
              isNull,
            );
          } else {
            expect(
              tester
                  .widget<PopupMenuButton<String>>(
                    find.byKey(
                      const ValueKey('paused-download-actions-pending'),
                    ),
                  )
                  .enabled,
              isFalse,
            );
          }
          await _tap(tester, find.byKey(ValueKey(actionKey)));
          expect(snapshot.calls, [
            pausing ? 'pause:pending' : 'resume:pending',
          ]);
          release.complete();
          await _pumpUntil(
            tester,
            () => pausing
                ? snapshot.entries.single.isPaused
                : snapshot.entries.single.isActive,
          );
          await tester.pump();
          final nextAction = pausing ? 'resume' : 'pause';
          expect(
            tester
                .widget<IconButton>(
                  find.byKey(ValueKey('$nextAction-download-pending')),
                )
                .onPressed,
            isNotNull,
          );
          expect(tester.takeException(), isNull);
        } finally {
          if (!release.isCompleted) release.complete();
        }
      },
    );
  }

  testWidgets('failed continue keeps paused state and offers a safe retry', (
    tester,
  ) async {
    await initialize(tester);
    final snapshot = _InteractiveDownloads([snapshotEntry('failed-resume')])
      ..failResume = true;
    cleanupSnapshot(tester, snapshot);
    await tester.pumpWidget(host(page(source: snapshot)));
    await tester.pumpAndSettle();
    await _tap(
      tester,
      find.byKey(const ValueKey('resume-download-failed-resume')),
    );
    await _pumpUntil(
      tester,
      () => find.text('离线操作未完成，请检查账号或本机存储后重试。').evaluate().isNotEmpty,
    );
    expect(snapshot.entries.single.isPaused, isTrue);
    expect(find.textContaining('private account'), findsNothing);
    expect(
      tester
          .widget<IconButton>(
            find.byKey(const ValueKey('resume-download-failed-resume')),
          )
          .onPressed,
      isNotNull,
    );
    snapshot.failResume = false;
    await _tap(
      tester,
      find.byKey(const ValueKey('resume-download-failed-resume')),
    );
    await _pumpUntil(tester, () => snapshot.entries.single.isActive);
    expect(snapshot.calls, ['resume:failed-resume', 'resume:failed-resume']);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'unknown-size paused progress stays still and keeps received bytes',
    (tester) async {
      await initialize(tester);
      final snapshot = _SnapshotDownloads([
        snapshotEntry('unknown-paused', received: 7, total: 0),
      ]);
      cleanupSnapshot(tester, snapshot);
      await tester.pumpWidget(host(page(source: snapshot)));
      await tester.pumpAndSettle();
      expect(find.textContaining('已暂停 · 已下载 7 B'), findsOneWidget);
      expect(find.byType(LinearProgressIndicator), findsNothing);
      expect(find.byTooltip('继续下载'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'cloud song menu continues a paused job instead of adding another',
    (tester) async {
      await initialize(tester);
      final source = Completer<PlaybackSource>();
      heldSources[_song.id] = source;
      await _drainAction(tester, () async {
        await downloads.enqueue(_song);
        await downloads.pause(downloads.entries.single.id);
        await downloads.waitForIdle();
      });
      final id = downloads.entries.single.id;
      heldSources.remove(_song.id);
      source.complete(
        PlaybackSource(
          trackId: _song.id,
          uri: Uri.https('offline.invalid', '/retired'),
        ),
      );
      deps.libraryController.seedTracksForTesting([_song]);
      await tester.pumpWidget(
        host(
          LibraryPage(
            libraryController: deps.libraryController,
            playbackCoordinator: deps.playbackCoordinator,
            onManageSources: () {},
            compact: true,
            downloads: deps.offlineDownloads,
          ),
        ),
      );
      await tester.pumpAndSettle();
      await _tap(tester, find.byTooltip('更多操作'));
      await tester.pumpAndSettle();
      expect(find.text('继续下载'), findsOneWidget);
      expect(find.text('下载到本机'), findsNothing);
      await _tap(tester, find.text('继续下载'));
      await _pumpUntil(tester, () => downloads.entries.single.isComplete);
      await _drainAction(tester, downloads.waitForIdle);
      expect(downloads.entries.single.id, id);
      expect(downloads.entries, hasLength(1));
      expect(find.text('已继续下载，可在“离线”中查看进度。'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'cloud menu does not claim success when a later pause wins resume',
    (tester) async {
      await initialize(tester);
      final snapshot = _InteractiveDownloads([snapshotEntry('superseded')])
        ..leavePausedOnResume = true;
      cleanupSnapshot(tester, snapshot);
      deps.libraryController.seedTracksForTesting([
        snapshot.entries.single.track,
      ]);
      await tester.pumpWidget(
        host(
          LibraryPage(
            libraryController: deps.libraryController,
            playbackCoordinator: deps.playbackCoordinator,
            onManageSources: () {},
            compact: true,
            downloads: snapshot,
          ),
        ),
      );
      await tester.pumpAndSettle();
      await _tap(tester, find.byTooltip('更多操作'));
      await tester.pumpAndSettle();
      await _tap(tester, find.text('继续下载'));
      await _pumpUntil(tester, () => snapshot.calls.isNotEmpty);
      await tester.pumpAndSettle();
      expect(snapshot.calls, ['resume:superseded']);
      expect(snapshot.entries.single.isPaused, isTrue);
      expect(find.text('已继续下载，可在“离线”中查看进度。'), findsNothing);
      expect(find.text('已加入离线下载，可在“离线”中查看进度。'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'offline empty entry returns to library and unavailable stays clear',
    (tester) async {
      await initialize(tester);
      var browsed = false;
      await tester.pumpWidget(host(page(onBrowse: () => browsed = true)));
      await tester.pumpAndSettle();
      expect(find.text('把想听的音乐留在本机'), findsOneWidget);
      await _tap(tester, find.text('去音乐库下载'));
      expect(browsed, isTrue);
      await tester.pumpWidget(
        host(
          OfflineDownloadsPage(
            downloads: null,
            playbackCoordinator: deps.playbackCoordinator,
            libraryController: deps.libraryController,
            onBrowseLibrary: () {},
            compact: true,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('此会话未启用离线存储'), findsOneWidget);
      expect(find.text('播放全部'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'offline connection states retain records and gate actions until ready',
    (tester) async {
      await initialize(tester);
      final snapshot = _InteractiveDownloads([
        snapshotEntry('connection-gated'),
      ]);
      cleanupSnapshot(tester, snapshot);
      await tester.pumpWidget(host(page(source: snapshot)));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('resume-download-connection-gated')),
        findsOneWidget,
      );
      for (final connection in [
        OfflineConnectionState.initializing,
        OfflineConnectionState.unavailable,
      ]) {
        snapshot.publishConnection(connection);
        await tester.pumpAndSettle();
        expect(
          find.byKey(ValueKey('offline-downloads-state-${connection.name}')),
          findsOneWidget,
        );
        expect(find.text('把想听的音乐留在本机'), findsNothing);
        expect(find.byTooltip('继续下载'), findsNothing);
        expect(find.byKey(const ValueKey('play-all-offline')), findsNothing);
        expect(snapshot.entries.single.id, 'connection-gated');
        expect(snapshot.calls, isEmpty);
      }
      snapshot.publishConnection(OfflineConnectionState.ready);
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('resume-download-connection-gated')),
        findsOneWidget,
      );
      await _drainAction(tester, snapshot.close);
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('offline-downloads-state-closed')),
        findsOneWidget,
      );
      expect(snapshot.entries.single.id, 'connection-gated');
      expect(snapshot.calls, isEmpty);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'library menu starts download and prevents duplicate active jobs',
    (tester) async {
      await initialize(tester);
      deps.libraryController.seedTracksForTesting([_song]);
      heldSources[_song.id] = Completer<PlaybackSource>();
      await tester.pumpWidget(
        host(
          LibraryPage(
            libraryController: deps.libraryController,
            playbackCoordinator: deps.playbackCoordinator,
            onManageSources: () {},
            compact: true,
            downloads: deps.offlineDownloads,
          ),
        ),
      );
      await tester.pumpAndSettle();
      await _tap(tester, find.byTooltip('更多操作'));
      await tester.pumpAndSettle();
      await _tap(tester, find.text('下载到本机'));
      await _pumpUntil(
        tester,
        () => find.text('已加入离线下载，可在“离线”中查看进度。').evaluate().isNotEmpty,
      );
      await tester.pumpAndSettle();
      await _tap(tester, find.byTooltip('更多操作'));
      await tester.pumpAndSettle();
      expect(find.text('下载中…'), findsOneWidget);
      final item = tester.widget<PopupMenuItem<String>>(
        find.ancestor(
          of: find.text('下载中…'),
          matching: find.byType(PopupMenuItem<String>),
        ),
      );
      expect(item.enabled, isFalse);
      expect(downloads.entries, hasLength(1));
      expect(tester.takeException(), isNull);
      await releaseHeldSources(tester);
    },
  );

  testWidgets('failed download retries, plays, and deletes after stopping', (
    tester,
  ) async {
    await initialize(tester);
    failTransfers = true;
    await _drainAction(tester, () async {
      await downloads.enqueue(_song);
      await downloads.waitForIdle();
    });
    final id = downloads.entries.single.id;
    await tester.pumpWidget(host(page()));
    await tester.pumpAndSettle();
    expect(find.textContaining('下载失败'), findsOneWidget);
    failTransfers = false;
    await _tap(tester, find.byKey(ValueKey('retry-download-$id')));
    await _pumpUntil(tester, () => downloads.entries.single.isComplete);
    await _drainAction(tester, downloads.waitForIdle);
    await tester.pumpAndSettle();
    await _tap(tester, find.byKey(const ValueKey('play-all-offline')));
    await _pumpUntil(tester, () => deps.playbackCoordinator.isPlaying);
    expect(deps.playbackCoordinator.currentTrack!.isOffline, isTrue);
    expect(deps.playbackCoordinator.queue, hasLength(1));
    await _tap(tester, find.byTooltip('更多操作'));
    await tester.pumpAndSettle();
    await _tap(tester, find.text('删除离线副本'));
    await tester.pumpAndSettle();
    expect(find.text('删除离线副本？'), findsOneWidget);
    expect(downloads.entries, hasLength(1));
    await _tap(tester, find.byKey(const ValueKey('confirm-remove-download')));
    // Removal publishes after its manifest and catalog commits complete.
    final emptyState = find.text('把想听的音乐留在本机');
    await _pumpUntil(
      tester,
      () =>
          downloads.entries.isEmpty &&
          deps.playbackCoordinator.queue.isEmpty &&
          tester.any(emptyState),
    );
    expect(engine.stops, greaterThan(0));
    expect(deps.playbackCoordinator.isPlaying, isFalse);
    expect(emptyState, findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('cancel button stops a pending URL resolution', (tester) async {
    await initialize(tester);
    heldSources[_song.id] = Completer<PlaybackSource>();
    await _drainAction(tester, () => downloads.enqueue(_song));
    final id = downloads.entries.single.id;
    await tester.pumpWidget(host(page()));
    await tester.pump(const Duration(milliseconds: 200));
    await _tap(tester, find.byKey(ValueKey('cancel-download-$id')));
    await _drainAction(tester, downloads.waitForIdle);
    await _pumpUntil(
      tester,
      () => find.textContaining('已取消').evaluate().isNotEmpty,
    );
    expect(downloads.hasActiveDownloads, isFalse);
    expect(downloads.entries.single.status, OfflineDownloadStatus.cancelled);
    expect(find.textContaining('已取消'), findsOneWidget);
    expect(find.byTooltip('重试下载'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await releaseHeldSources(tester);
  });

  testWidgets(
    'search status and sort restrict both play-all and clicked-track queues',
    (tester) async {
      await initialize(tester);
      final zeta = _song.copyWith(
        id: '115:zeta',
        sourceId: 'zeta',
        title: '共鸣 Zeta',
      );
      final alpha = _song.copyWith(
        id: '115:alpha',
        sourceId: 'alpha',
        title: '共鸣 Alpha',
      );
      final hidden = _song.copyWith(
        id: '115:hidden',
        sourceId: 'hidden',
        title: '隐藏的歌曲',
      );
      final failed = _song.copyWith(
        id: '115:failed',
        sourceId: 'failed',
        title: '共鸣 Failed',
      );
      await _drainAction(tester, () async {
        await downloads.enqueueBatch([zeta, alpha, hidden]);
        await downloads.waitForIdle();
        failTransfers = true;
        await downloads.enqueue(failed);
        await downloads.waitForIdle();
      });
      await tester.pumpWidget(host(page()));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('offline-search')),
        '共鸣',
      );
      await tester.pump();
      await choose(tester, 'offline-sort', '歌名');
      await _tap(tester, find.byKey(const ValueKey('play-all-offline')));
      final alphaId = downloads.entryFor(alpha)!.localTrack.id;
      final zetaId = downloads.entryFor(zeta)!.localTrack.id;
      await _pumpUntil(
        tester,
        () =>
            deps.playbackCoordinator.state.trackId == alphaId &&
            deps.playbackCoordinator.isPlaying,
      );
      await _drainAction(tester, deps.playbackCoordinator.flushSession);
      expect(deps.playbackCoordinator.queue.map((track) => track.id), [
        alphaId,
        zetaId,
      ]);
      await choose(tester, 'offline-status-filter', '已完成');
      expect(
        find.byKey(ValueKey('download-${downloads.entryFor(failed)!.id}')),
        findsNothing,
      );
      await _tap(
        tester,
        find.byKey(ValueKey('download-${downloads.entryFor(zeta)!.id}')),
      );
      await _pumpUntil(
        tester,
        () =>
            deps.playbackCoordinator.state.trackId == zetaId &&
            deps.playbackCoordinator.isPlaying,
      );
      await _drainAction(tester, deps.playbackCoordinator.flushSession);
      expect(engine.state.trackId, zetaId);
      expect(engine.state.status, PlaybackStatus.playing);
      expect(deps.playbackCoordinator.queue.map((track) => track.id), [
        alphaId,
        zetaId,
      ]);
      await choose(tester, 'offline-status-filter', '失败');
      expect(find.byKey(const ValueKey('play-all-offline')), findsNothing);
      expect(find.byTooltip('重试下载'), findsOneWidget);
      expect(find.byTooltip('移除下载记录'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('no-match state clears search status and sorting together', (
    tester,
  ) async {
    await initialize(tester);
    await _drainAction(tester, () async {
      await downloads.enqueue(_song);
      await downloads.waitForIdle();
    });
    await tester.pumpWidget(host(page()));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('offline-search')),
      '没有这个文件名',
    );
    await tester.pump();
    await choose(tester, 'offline-status-filter', '失败');
    await choose(tester, 'offline-sort', '大小');
    expect(find.text('离线列表中没有匹配的歌曲'), findsOneWidget);
    expect(find.text('把想听的音乐留在本机'), findsNothing);
    await _tap(tester, find.text('清除筛选'));
    await tester.pump();
    expect(
      tester
          .widget<TextField>(find.byKey(const ValueKey('offline-search')))
          .controller!
          .text,
      isEmpty,
    );
    expect(
      tester
          .widget<DropdownButton<OfflineEntryFilter>>(
            find.byKey(const ValueKey('offline-status-filter')),
          )
          .value,
      OfflineEntryFilter.all,
    );
    expect(
      tester
          .widget<DropdownButton<OfflineEntrySort>>(
            find.byKey(const ValueKey('offline-sort')),
          )
          .value,
      OfflineEntrySort.original,
    );
    expect(find.byKey(const ValueKey('play-all-offline')), findsOneWidget);
    expect(find.text('离线列表中没有匹配的歌曲'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  for (final size in [const Size(390, 844), const Size(1280, 800)]) {
    testWidgets(
      'offline browsing controls fit and unknown-size progress reorders at ${size.width}',
      (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = size;
        await initialize(tester);
        final unknown = OfflineDownload(
          id: 'unknown',
          accountId: 'fixture',
          track: _song.copyWith(title: '正在下载的长标题：从这里去往尚未抵达的远方', fileSize: 0),
          status: OfflineDownloadStatus.downloading,
          filePath: '/unopened/unknown',
          receivedBytes: 1,
        );
        final known = OfflineDownload(
          id: 'known',
          accountId: 'fixture',
          track: _song.copyWith(id: '115:known', title: '已知大小', fileSize: 5),
          status: OfflineDownloadStatus.failed,
          filePath: '/unopened/known',
          totalBytes: 5,
        );
        final snapshot = _SnapshotDownloads([unknown, known]);
        addTearDown(() async {
          await tester.pumpWidget(const SizedBox.shrink());
          await _drainAction(tester, snapshot.close);
        });
        await tester.pumpWidget(
          host(page(compact: size.width < 720, source: snapshot)),
        );
        await tester.pump();
        await choose(tester, 'offline-sort', '大小');
        expect(
          tester.getTopLeft(find.byKey(const ValueKey('download-unknown'))).dy,
          lessThan(
            tester.getTopLeft(find.byKey(const ValueKey('download-known'))).dy,
          ),
        );
        snapshot.publish([unknown.copyWith(receivedBytes: 10), known]);
        await tester.pump();
        expect(
          tester.getTopLeft(find.byKey(const ValueKey('download-known'))).dy,
          lessThan(
            tester
                .getTopLeft(find.byKey(const ValueKey('download-unknown')))
                .dy,
          ),
        );
        expect(find.textContaining('10 B'), findsOneWidget);
        for (final key in [
          'offline-search',
          'offline-status-filter',
          'offline-sort',
        ]) {
          final rectangle = tester.getRect(find.byKey(ValueKey(key)));
          expect(rectangle.left, greaterThanOrEqualTo(0));
          expect(rectangle.right, lessThanOrEqualTo(size.width));
        }
        await choose(tester, 'offline-status-filter', '进行中');
        expect(find.byKey(const ValueKey('download-known')), findsNothing);
        expect(find.byTooltip('取消下载'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets(
    'completed offline copy can be favorited and saved to a playlist',
    (tester) async {
      await initialize(tester);
      await _drainAction(tester, () async {
        await downloads.enqueue(_song);
        await downloads.waitForIdle();
        await deps.libraryController.createPlaylist('旅途');
      });
      final localId = downloads.completedTracks.single.id;
      await tester.pumpWidget(host(page()));
      await tester.pumpAndSettle();
      await _tap(tester, find.byTooltip('收藏'));
      await tester.pumpAndSettle();
      expect(deps.libraryController.isFavorite(localId), isTrue);
      await _tap(tester, find.byTooltip('更多操作'));
      await tester.pumpAndSettle();
      await _tap(tester, find.text('添加到歌单'));
      await tester.pumpAndSettle();
      await _tap(tester, find.text('旅途'));
      await tester.pumpAndSettle();
      expect(deps.libraryController.playlists.single.trackIds, [localId]);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'cancel and close release timeout without completing URL resolver',
    (tester) async {
      await initialize(tester);
      final pendingSource = Completer<PlaybackSource>();
      heldSources[_song.id] = pendingSource;
      await _drainAction(tester, () => downloads.enqueue(_song));
      final id = downloads.entries.single.id;
      await tester.pumpWidget(host(page()));
      await tester.pump(const Duration(milliseconds: 200));
      await _tap(tester, find.byKey(ValueKey('cancel-download-$id')));
      await _drainAction(tester, downloads.waitForIdle);
      await tester.pumpWidget(const SizedBox.shrink());
      await _drainAction(tester, downloads.close);
      expect(pendingSource.isCompleted, isFalse);
      // Keep the transport unresolved: Flutter's pending-timer invariant checks
      // that cancel/close released its own timeout rather than hiding the leak.
      heldSources.clear();
    },
  );

  testWidgets('deleting copy also stops a cloud track using its cached file', (
    tester,
  ) async {
    await initialize(tester);
    await _drainAction(tester, () async {
      await downloads.enqueue(_song);
      await downloads.waitForIdle();
      await deps.playbackCoordinator.playQueue([_song]);
    });
    expect(deps.playbackCoordinator.currentTrack!.id, _song.id);
    expect(deps.playbackCoordinator.isPlaying, isTrue);
    final stopsBeforeDelete = engine.stops;
    await tester.pumpWidget(host(page()));
    await tester.pumpAndSettle();
    await _tap(tester, find.byTooltip('更多操作'));
    await tester.pumpAndSettle();
    await _tap(tester, find.text('删除离线副本'));
    await tester.pumpAndSettle();
    await _tap(tester, find.byKey(const ValueKey('confirm-remove-download')));
    await _pumpUntil(tester, () => downloads.entries.isEmpty);
    expect(engine.stops, greaterThan(stopsBeforeDelete));
    expect(deps.playbackCoordinator.isPlaying, isFalse);
    // The original cloud identity remains available for later streaming.
    expect(deps.playbackCoordinator.queue.single.id, _song.id);
    expect(tester.takeException(), isNull);
  });

  for (final size in [const Size(390, 844), const Size(1280, 800)]) {
    for (final light in [false, true]) {
      testWidgets(
        'pause controls fit ${size.width} ${light ? 'light' : 'dark'}',
        (tester) async {
          tester.view.devicePixelRatio = 1;
          tester.view.physicalSize = size;
          await initialize(tester);
          final snapshot = _InteractiveDownloads([
            snapshotEntry('paused-view'),
            snapshotEntry(
              'active-view',
              title: '正在下载：去往更远的海岸线',
              status: OfflineDownloadStatus.downloading,
              received: 3,
              total: 8,
            ),
            snapshotEntry(
              'queued-view',
              title: '等待下载：另一段尚未开始的旋律',
              status: OfflineDownloadStatus.queued,
              received: 0,
            ),
            snapshotEntry(
              'failed-view',
              title: '暂未完成：还有下一次出发',
              status: OfflineDownloadStatus.failed,
            ),
          ]);
          cleanupSnapshot(tester, snapshot);
          final boundary = GlobalKey();
          await tester.pumpWidget(
            RepaintBoundary(
              key: boundary,
              child: host(
                page(compact: size.width < 720, source: snapshot),
                light: light,
              ),
            ),
          );
          await tester.pumpAndSettle();
          for (final key in [
            'offline-search',
            'offline-status-filter',
            'offline-sort',
            'resume-download-paused-view',
            'paused-download-actions-paused-view',
            'pause-download-active-view',
            'cancel-download-active-view',
          ]) {
            final rect = tester.getRect(find.byKey(ValueKey(key)));
            expect(rect.left, greaterThanOrEqualTo(0));
            expect(rect.right, lessThanOrEqualTo(size.width));
          }
          expect(find.textContaining('已暂停 · 2 B / 4 B'), findsOneWidget);
          expect(tester.takeException(), isNull);
          await capture(tester, boundary, size, light: light, state: 'all');
          await choose(tester, 'offline-status-filter', '已暂停');
          expect(
            find.byKey(const ValueKey('download-paused-view')),
            findsOneWidget,
          );
          expect(
            find.byKey(const ValueKey('download-active-view')),
            findsNothing,
          );
          await capture(
            tester,
            boundary,
            size,
            light: light,
            state: 'paused-filter',
          );
          await _tap(
            tester,
            find.byKey(const ValueKey('paused-download-actions-paused-view')),
          );
          await tester.pumpAndSettle();
          expect(find.text('取消下载'), findsOneWidget);
          expect(find.text('移除下载记录'), findsOneWidget);
          for (final key in [
            'cancel-download-paused-view',
            'remove-download-paused-view',
          ]) {
            final rect = tester.getRect(find.byKey(ValueKey(key)));
            expect(rect.left, greaterThanOrEqualTo(0));
            expect(rect.right, lessThanOrEqualTo(size.width));
            expect(rect.bottom, lessThanOrEqualTo(size.height));
          }
          expect(tester.takeException(), isNull);
          await capture(
            tester,
            boundary,
            size,
            light: light,
            state: 'paused-actions',
          );
          await tester.tapAt(const Offset(4, 4));
          await tester.pumpAndSettle();
        },
      );
    }
  }

  for (final configuration in [
    (size: const Size(390, 844), light: false),
    (size: const Size(1280, 800), light: false),
    (size: const Size(390, 844), light: true),
  ]) {
    final size = configuration.size;
    final light = configuration.light;
    testWidgets(
      'offline page and navigation fit ${size.width} ${light ? 'light' : 'dark'}',
      (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = size;
        await initialize(tester);
        await _drainAction(tester, () async {
          await downloads.enqueue(_song);
          await downloads.waitForIdle();
          failTransfers = true;
          await downloads.enqueue(
            _song.copyWith(
              id: '115:failed-ui',
              sourceId: 'failed-ui',
              title: '未完成的旅行：写给那些还没有抵达的远方',
            ),
          );
          await downloads.waitForIdle();
          failTransfers = false;
          final active = _song.copyWith(
            id: '115:active-ui',
            sourceId: 'active-ui',
            title: '去往远方的列车',
          );
          transferStreams[active.id] = StreamController<List<int>>();
          await downloads.enqueue(active);
          transferStreams[active.id]!.add([1, 2]);
        });
        await _pumpUntil(
          tester,
          () => downloads.entries.last.receivedBytes == 2,
        );
        final boundary = GlobalKey();
        await tester.pumpWidget(
          RepaintBoundary(
            key: boundary,
            child: host(
              AppShell(
                themeMode: light ? ThemeMode.light : ThemeMode.dark,
                onThemeModeChanged: (_) {},
                dependencies: deps,
              ),
              light: light,
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 200));
        await _tap(tester, find.byKey(const ValueKey('navigation-downloads')));
        await tester.pump(const Duration(milliseconds: 200));
        expect(
          find.byKey(const ValueKey('offline-storage-summary')),
          findsOneWidget,
        );
        expect(find.textContaining('已离线 1 首'), findsOneWidget);
        expect(find.textContaining('下载失败'), findsOneWidget);
        final errorText = tester.widget<Text>(find.text('未收到完整音频，请重试'));
        final foreground = errorText.style!.color!.computeLuminance();
        final background = (light ? AppTheme.light : AppTheme.dark)
            .scaffoldBackgroundColor
            .computeLuminance();
        final contrast = foreground > background
            ? (foreground + 0.05) / (background + 0.05)
            : (background + 0.05) / (foreground + 0.05);
        expect(contrast, greaterThanOrEqualTo(4.5));
        expect(find.textContaining('2 B / 4 B'), findsOneWidget);
        expect(
          tester
              .widget<LinearProgressIndicator>(
                find.descendant(
                  of: find.byType(OfflineDownloadsPage),
                  matching: find.byType(LinearProgressIndicator),
                ),
              )
              .value,
          0.5,
        );
        expect(find.byTooltip('取消下载'), findsOneWidget);
        expect(
          find.byKey(const ValueKey('navigation-settings')),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);
        await capture(tester, boundary, size, light: light);
        expect(tester.takeException(), isNull);
        await releaseHeldSources(tester);
      },
    );
  }
}
