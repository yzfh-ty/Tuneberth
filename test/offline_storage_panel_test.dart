import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tuneberth/app/app_theme.dart';
import 'package:tuneberth/core/storage/app_preferences.dart';
import 'package:tuneberth/features/offline/data/offline_download_manager.dart';
import 'package:tuneberth/features/offline/domain/offline_storage_budget.dart';
import 'package:tuneberth/features/offline/presentation/offline_storage_panel.dart';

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
  expect(done, isTrue, reason: 'storage operation did not complete');
  if (failure != null) Error.throwWithStackTrace(failure!, trace!);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test(
    'quota persists through reload and unlimited clears the saved limit',
    () async {
      final preferences = await AppPreferences.load();
      expect(preferences.offlineStorageQuotaBytes, isNull);
      await preferences.setOfflineStorageQuotaBytes(
        OfflineStorageBudget.gibibyte,
      );
      final raw = await SharedPreferences.getInstance();
      await raw.reload();
      expect(
        AppPreferences.fromSharedPreferences(raw).offlineStorageQuotaBytes,
        OfflineStorageBudget.gibibyte,
      );
      await preferences.setOfflineStorageQuotaBytes(null);
      await raw.reload();
      expect(
        AppPreferences.fromSharedPreferences(raw).offlineStorageQuotaBytes,
        isNull,
      );
      await expectLater(
        preferences.setOfflineStorageQuotaBytes(0),
        throwsArgumentError,
      );
      await expectLater(
        preferences.setOfflineStorageQuotaBytes(-1),
        throwsArgumentError,
      );
      for (final invalid in <Object>['1234', false, -1, 0, 1.5]) {
        SharedPreferences.setMockInitialValues({
          'tuneberth.offline.storage_quota_bytes': invalid,
        });
        expect((await AppPreferences.load()).offlineStorageQuotaBytes, isNull);
      }
    },
  );

  for (final width in [390.0, 1280.0]) {
    testWidgets('storage limit saves reads back and fits $width', (
      tester,
    ) async {
      tester.view.physicalSize = Size(width, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      final output = Platform.environment['TUNEBERTH_CAPTURE_DIR'];
      late Directory directory;
      await tester.runAsync(() async {
        directory = await Directory.systemTemp.createTemp(
          'tuneberth-storage-ui-',
        );
        if (output != null) {
          await (FontLoader('MaterialIcons')
                ..addFont(rootBundle.load('fonts/MaterialIcons-Regular.otf')))
              .load();
          final font = File('C:/Windows/Fonts/msyh.ttc');
          if (await font.exists()) {
            await (FontLoader('Microsoft YaHei')..addFont(
                  Future.value(ByteData.sublistView(await font.readAsBytes())),
                ))
                .load();
          }
        }
      });
      final preferences = await AppPreferences.load();
      var saveQuota = preferences.setOfflineStorageQuotaBytes;
      final downloads = OfflineDownloadManager(
        directory: directory,
        resolveSource: (_, _) => throw StateError('unexpected network request'),
        accountId: () => null,
        sessionEpoch: () => 1,
        saveStorageQuota: (value) => saveQuota(value),
      );
      Future<void>? closing;
      Future<void> close() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await _drain(tester, () => closing ??= downloads.close());
        await tester.runAsync(() async {
          if (await directory.exists()) await directory.delete(recursive: true);
        });
      }

      addTearDown(close);
      await _drain(tester, downloads.initialize);
      final boundary = GlobalKey();
      Widget host(bool light, {Future<void> Function(int?)? save}) {
        saveQuota = save ?? preferences.setOfflineStorageQuotaBytes;
        final theme = light ? AppTheme.light : AppTheme.dark;
        return RepaintBoundary(
          key: boundary,
          child: MaterialApp(
            debugShowCheckedModeBanner: false,
            theme: output == null
                ? theme
                : theme.copyWith(
                    textTheme: theme.textTheme.apply(
                      fontFamily: 'Microsoft YaHei',
                    ),
                  ),
            home: Scaffold(
              body: SingleChildScrollView(
                padding: const EdgeInsets.all(24),
                child: Align(
                  alignment: Alignment.topLeft,
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 720),
                    child: OfflineStoragePanel(downloads: downloads),
                  ),
                ),
              ),
            ),
          ),
        );
      }

      for (final light in [false, true]) {
        await tester.pumpWidget(host(light));
        await tester.tap(find.byType(DropdownButtonFormField<int>));
        await tester.pumpAndSettle();
        final selected = downloads.storageQuotaBytes == null ? '1 GB' : '5 GB';
        await tester.tap(find.text(selected).last);
        await tester.pump();
        for (
          var i = 0;
          i < 300 &&
              find.byType(CircularProgressIndicator).evaluate().isNotEmpty;
          i++
        ) {
          await tester.pump(const Duration(milliseconds: 16));
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 1)),
          );
        }
        await tester.pumpAndSettle();
        expect(find.byType(CircularProgressIndicator), findsNothing);
        expect(
          find.byKey(const ValueKey('offline-storage-error')),
          findsNothing,
        );
        expect(
          preferences.offlineStorageQuotaBytes,
          downloads.storageQuotaBytes,
        );
        expect(downloads.storageQuotaBytes, isNotNull);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpWidget(host(light));
        expect(find.text(selected), findsOneWidget);
        expect(tester.takeException(), isNull);
        if (output != null) {
          await tester.pumpAndSettle();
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
                '$output/storage-${width.toInt()}-${light ? 'light' : 'dark'}.png',
              ).writeAsBytes(bytes!.buffer.asUint8List());
            } finally {
              image.dispose();
            }
          });
        }
      }
      final before = downloads.storageQuotaBytes;
      await tester.pumpWidget(
        host(false, save: (_) async => throw StateError('private path/token')),
      );
      await tester.tap(find.byType(DropdownButtonFormField<int>));
      await tester.pumpAndSettle();
      await tester.tap(find.text('不限额').last);
      await tester.pump();
      for (
        var i = 0;
        i < 300 &&
            find
                .byKey(const ValueKey('offline-storage-error'))
                .evaluate()
                .isEmpty;
        i++
      ) {
        await tester.pump(const Duration(milliseconds: 16));
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 1)),
        );
      }
      await tester.pumpAndSettle();
      expect(downloads.storageQuotaBytes, before);
      expect(find.text('离线存储限额未能保存，请重试。'), findsOneWidget);
      expect(find.textContaining('private'), findsNothing);
      expect(find.byType(CircularProgressIndicator), findsNothing);
      await close();
    });
  }
}
