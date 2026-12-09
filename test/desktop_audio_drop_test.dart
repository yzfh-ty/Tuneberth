import 'dart:async';
import 'dart:io';

import 'package:desktop_drop/desktop_drop.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:tuneberth/app/app.dart';
import 'package:tuneberth/app/app_dependencies.dart';
import 'package:tuneberth/app/app_theme.dart';
import 'package:tuneberth/core/storage/music_database.dart';
import 'package:tuneberth/features/library/presentation/desktop_audio_drop_target.dart';

Future<void> _native(
  WidgetTester tester,
  String method,
  Object arguments,
) async {
  final response = Completer<ByteData?>();
  const codec = StandardMethodCodec();
  await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
    'desktop_drop',
    codec.encodeMethodCall(MethodCall(method, arguments)),
    response.complete,
  );
  final bytes = await response.future;
  if (bytes != null) codec.decodeEnvelope(bytes);
}

Future<void> _drop(WidgetTester tester, List<String> paths) async {
  await _native(tester, 'entered', [100.0, 100.0]);
  await _native(tester, 'performOperation', paths);
}

Future<void> _drain(WidgetTester tester, Future<void> operation) async {
  var done = false;
  Object? error;
  unawaited(
    operation.then(
      (_) => done = true,
      onError: (Object value) {
        error = value;
        done = true;
      },
    ),
  );
  for (var i = 0; i < 200 && !done; i++) {
    await tester.pump();
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 1)),
    );
  }
  expect(done, isTrue, reason: 'The file-open graph did not drain');
  if (error != null) throw error!;
}

void main() {
  for (final light in [false, true]) {
    testWidgets(
      'drag feedback fits large text in ${light ? 'light' : 'dark'} mode',
      (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(375, 600);
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final notices = <String>[];
        final opened = <List<String>>[];
        Widget host(bool enabled) => MaterialApp(
          theme: light ? AppTheme.light : AppTheme.dark,
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(
              textScaler: const TextScaler.linear(3),
              disableAnimations: true,
            ),
            child: DesktopAudioDropTarget(
              enabled: enabled,
              onOpen: (paths) async => opened.add(paths),
              onNotice: notices.add,
              child: child!,
            ),
          ),
          home: const Scaffold(body: Text('player')),
        );
        await tester.pumpWidget(host(true));
        await _native(tester, 'entered', [100.0, 100.0]);
        await tester.pump();
        expect(
          find.byKey(const ValueKey('desktop-audio-drop-hint')),
          findsOneWidget,
        );
        expect(find.textContaining('Ctrl+O'), findsOneWidget);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(host(false));
        await tester.pump();
        expect(
          find.byKey(const ValueKey('desktop-audio-drop-hint')),
          findsNothing,
        );
        await _drop(tester, ['/music/song.flac']);
        expect(opened, isEmpty);
        expect(notices, isEmpty);
      },
    );
  }

  testWidgets(
    'native drops reuse ordered file import without scanning siblings',
    (tester) async {
      final deps = (await tester.runAsync(
        () async => AppDependencies.createInMemory(
          database: await MusicDatabase.openInMemory(),
        ),
      ))!;
      final directory = await tester.runAsync(
        () => Directory.systemTemp.createTemp('tuneberth-drop-'),
      );
      final first = File(p.join(directory!.path, '第一首.wav'));
      final second = File(p.join(directory.path, 'a #% b.wav'));
      addTearDown(() async {
        await tester.pumpAndSettle();
        await tester.runAsync(() => Future<void>.delayed(Duration.zero));
        await tester.pumpWidget(const SizedBox.shrink());
        await _drain(tester, deps.dispose());
        await tester.runAsync(deps.database!.close);
        await tester.runAsync(() => directory.delete(recursive: true));
      });
      await tester.runAsync(() async {
        await first.writeAsBytes([1]);
        await second.writeAsBytes([2]);
        await File(p.join(directory.path, 'unselected.wav')).writeAsBytes([3]);
      });
      await tester.pumpWidget(TuneberthApp(dependencies: deps));
      await tester.pumpAndSettle();
      await tester.runAsync(() async {
        tester.widget<DropTarget>(find.byType(DropTarget)).onDragDone!(
          DropDoneDetails(
            files: [
              second.uri.toString(),
              first.path,
              second.path,
            ].map(DropItemFile.new).toList(),
            localPosition: const Offset(100, 100),
            globalPosition: const Offset(100, 100),
          ),
        );
        await deps.audioFiles.waitForIdle();
      });
      await tester.pumpAndSettle();
      expect(deps.playbackCoordinator.queue.map((track) => track.filePath), [
        second.path,
        first.path,
      ]);
      expect(deps.playbackCoordinator.isPlaying, isTrue);
      expect(deps.libraryController.tracks, hasLength(2));
      expect(deps.libraryController.localFolders, isEmpty);
      expect(find.text('已打开 2 首音频。'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('desktop-audio-drop-hint')),
        findsNothing,
      );

      await tester.runAsync(() async {
        tester.widget<DropTarget>(find.byType(DropTarget)).onDragDone!(
          DropDoneDetails(
            files: [
              DropItemFile(first.path),
              DropItemDirectory(directory.path, []),
              DropItemFile('https://example.test/private.mp3?secret=1'),
            ],
            localPosition: const Offset(100, 100),
            globalPosition: const Offset(100, 100),
          ),
        );
        await deps.audioFiles.waitForIdle();
      });
      await tester.pumpAndSettle();
      expect(deps.playbackCoordinator.queue.map((track) => track.filePath), [
        first.path,
      ]);
      expect(deps.libraryController.tracks, hasLength(2));
      expect(deps.libraryController.localFolders, isEmpty);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('invalid drops leave playback intact and show safe guidance', (
    tester,
  ) async {
    final deps = AppDependencies.createInMemory();
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      await _drain(tester, deps.dispose());
    });
    await tester.pumpWidget(TuneberthApp(dependencies: deps));
    await tester.pumpAndSettle();
    await _drop(tester, [
      'https://example.test/private.flac?secret=1',
      'relative.wav',
    ]);
    await tester.pump();
    expect(find.text('请拖入本地音频文件；添加文件夹请使用“音乐来源”。'), findsOneWidget);
    expect(deps.playbackCoordinator.queue, isEmpty);
    await _drop(tester, List.filled(257, '/music/private.flac'));
    await tester.pumpAndSettle();
    expect(find.text('一次最多拖入 256 个文件，请分批打开。'), findsOneWidget);
    expect(deps.libraryController.tracks, isEmpty);
    expect(tester.takeException(), isNull);
  });
}
