import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/app/app_theme.dart';
import 'package:tuneberth/features/settings/presentation/backup_export_panel.dart';

const _button = ValueKey('backup-export-button');
const _error = ValueKey('backup-export-error');
const _success = ValueKey('backup-export-success');

Widget _host({
  required Future<Uint8List> Function() capture,
  required BackupArchiveSaver save,
  ThemeData? theme,
  GlobalKey? boundary,
}) => RepaintBoundary(
  key: boundary,
  child: MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: theme ?? AppTheme.light,
    home: Scaffold(
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: Align(
          alignment: Alignment.topLeft,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 720),
            child: BackupExportPanel(
              captureArchive: capture,
              saveArchive: save,
            ),
          ),
        ),
      ),
    ),
  ),
);

void main() {
  testWidgets('exports captured bytes and waits for the destination write', (
    tester,
  ) async {
    final archive = Uint8List.fromList([11, 22, 33]);
    final written = Completer<String?>();
    Uint8List? savedBytes;
    String? savedName;
    await tester.pumpWidget(
      _host(
        capture: () async => archive,
        save: (bytes, fileName) {
          savedBytes = bytes;
          savedName = fileName;
          return written.future;
        },
      ),
    );
    expect(find.textContaining('收藏、歌单、播放历史、歌词偏移和设置'), findsOneWidget);
    expect(find.text('不包含音频文件和登录凭据。'), findsOneWidget);
    await tester.tap(find.byKey(_button));
    await tester.pump();
    expect(savedBytes, orderedEquals(archive));
    expect(savedName, matches(r'^Tuneberth-\d{4}-\d{2}-\d{2}\.tuneberth$'));
    expect(find.text('正在保存备份…'), findsOneWidget);
    expect(find.byKey(_success), findsNothing);
    expect(tester.widget<FilledButton>(find.byKey(_button)).onPressed, isNull);

    written.complete('content://private/document/backups/credentials');
    await tester.pumpAndSettle();
    expect(find.text('用户数据已导出，请妥善保管备份文件。'), findsOneWidget);
    expect(find.textContaining('content://'), findsNothing);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(
      tester.widget<FilledButton>(find.byKey(_button)).onPressed,
      isNotNull,
    );
  });

  testWidgets('busy guard rejects rapid taps during capture and saving', (
    tester,
  ) async {
    final captured = Completer<Uint8List>();
    final written = Completer<String?>();
    var captures = 0;
    var saves = 0;
    await tester.pumpWidget(
      _host(
        capture: () {
          captures++;
          return captured.future;
        },
        save: (_, _) {
          saves++;
          return written.future;
        },
      ),
    );
    await tester.tap(find.byKey(_button));
    await tester.tap(find.byKey(_button));
    await tester.pump();
    expect(captures, 1);
    expect(saves, 0);
    expect(find.text('正在生成备份…'), findsOneWidget);
    captured.complete(Uint8List.fromList([7]));
    await tester.pump();
    await tester.tap(find.byKey(_button));
    expect(captures, 1);
    expect(saves, 1);
    written.complete('/private/path/backup.tuneberth');
    await tester.pumpAndSettle();
    expect(find.byKey(_success), findsOneWidget);
  });

  testWidgets('capture failure is private and can be retried', (tester) async {
    var captures = 0;
    var saves = 0;
    await tester.pumpWidget(
      _host(
        capture: () async {
          captures++;
          if (captures == 1) throw StateError('private path/token');
          return Uint8List.fromList([7]);
        },
        save: (_, _) async {
          saves++;
          return '/backup';
        },
      ),
    );
    await tester.tap(find.byKey(_button));
    await tester.pumpAndSettle();
    expect(find.text('备份数据未能生成，请稍后重试。'), findsOneWidget);
    expect(find.textContaining('private'), findsNothing);
    expect(saves, 0);
    await tester.tap(find.byKey(_button));
    await tester.pumpAndSettle();
    expect(find.byKey(_error), findsNothing);
    expect(find.byKey(_success), findsOneWidget);
    expect(captures, 2);
    expect(saves, 1);
  });

  testWidgets('save failure is private and retries capture and save', (
    tester,
  ) async {
    var captures = 0;
    var saves = 0;
    await tester.pumpWidget(
      _host(
        capture: () async {
          captures++;
          return Uint8List.fromList([captures]);
        },
        save: (_, _) async {
          saves++;
          if (saves == 1) throw StateError('private path/token');
          return '/backup';
        },
      ),
    );
    await tester.tap(find.byKey(_button));
    await tester.pumpAndSettle();
    expect(find.text('备份文件未能保存，请检查目标位置后重试。'), findsOneWidget);
    expect(find.textContaining('private'), findsNothing);
    await tester.tap(find.byKey(_button));
    await tester.pumpAndSettle();
    expect(find.byKey(_error), findsNothing);
    expect(find.byKey(_success), findsOneWidget);
    expect(captures, 2);
    expect(saves, 2);
  });

  testWidgets('cancel returns to idle without a success or failure notice', (
    tester,
  ) async {
    var saves = 0;
    await tester.pumpWidget(
      _host(
        capture: () async => Uint8List.fromList([7]),
        save: (_, _) async {
          saves++;
          return null;
        },
      ),
    );
    for (var attempt = 0; attempt < 2; attempt++) {
      await tester.tap(find.byKey(_button));
      await tester.pumpAndSettle();
      expect(find.byKey(_error), findsNothing);
      expect(find.byKey(_success), findsNothing);
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(
        tester.widget<FilledButton>(find.byKey(_button)).onPressed,
        isNotNull,
      );
    }
    expect(saves, 2);
  });

  testWidgets('disposed capture does not open a late save dialog', (
    tester,
  ) async {
    final captured = Completer<Uint8List>();
    var saves = 0;
    await tester.pumpWidget(
      _host(
        capture: () => captured.future,
        save: (_, _) async {
          saves++;
          return '/backup';
        },
      ),
    );
    await tester.tap(find.byKey(_button));
    await tester.pumpWidget(const SizedBox.shrink());
    captured.complete(Uint8List.fromList([7]));
    await tester.pumpAndSettle();
    expect(saves, 0);
    expect(tester.takeException(), isNull);
  });

  testWidgets('disposed save failure does not update an unmounted widget', (
    tester,
  ) async {
    final written = Completer<String?>();
    await tester.pumpWidget(
      _host(
        capture: () async => Uint8List.fromList([7]),
        save: (_, _) => written.future,
      ),
    );
    await tester.tap(find.byKey(_button));
    await tester.pump();
    await tester.pumpWidget(const SizedBox.shrink());
    written.completeError(StateError('private path/token'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('keyboard activation and announced result remain accessible', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    try {
      var saves = 0;
      await tester.pumpWidget(
        _host(
          capture: () async => Uint8List.fromList([7]),
          save: (_, _) async {
            saves++;
            return '/backup';
          },
        ),
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(saves, 1);
      expect(
        tester.getSemantics(find.byKey(_success)).flagsCollection.isLiveRegion,
        isTrue,
      );
    } finally {
      semantics.dispose();
    }
  });

  for (final width in [320.0, 1280.0]) {
    for (final light in [true, false]) {
      testWidgets('export fits $width in ${light ? 'light' : 'dark'} theme', (
        tester,
      ) async {
        tester.view.physicalSize = Size(width, 600);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetDevicePixelRatio);
        addTearDown(tester.view.resetPhysicalSize);
        const definedOutput = String.fromEnvironment('TUNEBERTH_CAPTURE_DIR');
        final output =
            Platform.environment['TUNEBERTH_CAPTURE_DIR'] ??
            (definedOutput.isEmpty ? null : definedOutput);
        var theme = light ? AppTheme.light : AppTheme.dark;
        if (output != null) {
          await tester.runAsync(() async {
            await (FontLoader('MaterialIcons')
                  ..addFont(rootBundle.load('fonts/MaterialIcons-Regular.otf')))
                .load();
            final font = File('C:/Windows/Fonts/msyh.ttc');
            if (await font.exists()) {
              await (FontLoader('Microsoft YaHei')..addFont(
                    Future.value(
                      ByteData.sublistView(await font.readAsBytes()),
                    ),
                  ))
                  .load();
            }
          });
          theme = theme.copyWith(
            textTheme: theme.textTheme.apply(fontFamily: 'Microsoft YaHei'),
          );
        }
        final boundary = GlobalKey();
        final written = Completer<String?>();
        await tester.pumpWidget(
          _host(
            capture: () async => Uint8List.fromList([7]),
            save: (_, _) => written.future,
            theme: theme,
            boundary: boundary,
          ),
        );

        Future<void> screenshot(String state) async {
          if (output == null) return;
          await tester.pump(const Duration(milliseconds: 160));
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
                '$output/backup-export-${width.toInt()}-${light ? 'light' : 'dark'}-$state.png',
              ).writeAsBytes(bytes!.buffer.asUint8List());
            } finally {
              image.dispose();
            }
          });
        }

        expect(tester.takeException(), isNull);
        await screenshot('idle');
        await tester.tap(find.byKey(_button));
        await tester.pump();
        expect(tester.takeException(), isNull);
        expect(find.text('正在保存备份…'), findsOneWidget);
        await screenshot('busy');
        written.completeError(StateError('private path/token'));
        await tester.pumpAndSettle();
        expect(find.byKey(_error), findsOneWidget);
        expect(tester.takeException(), isNull);
        await screenshot('error');
      });
    }
  }
}
