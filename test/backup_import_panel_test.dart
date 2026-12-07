import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/app/app_theme.dart';
import 'package:tuneberth/core/backup/backup_archive.dart';
import 'package:tuneberth/features/settings/presentation/backup_import_panel.dart';

Widget _host({
  required Future<Uint8List?> Function() pick,
  required Future<void> Function(Uint8List) prepare,
  ThemeData? theme,
}) => MaterialApp(
  theme: theme ?? AppTheme.light,
  home: Scaffold(
    body: SingleChildScrollView(
      padding: const EdgeInsets.all(24),
      child: BackupImportPanel(pickArchive: pick, prepareRestore: prepare),
    ),
  ),
);

void main() {
  testWidgets(
    'selection must finish before the exact bytes reach host preparation',
    (tester) async {
      final selected = Completer<Uint8List?>();
      final prepared = Completer<void>();
      final bytes = Uint8List.fromList([1, 2, 3]);
      var picks = 0;
      Uint8List? received;
      await tester.pumpWidget(
        _host(
          pick: () {
            picks++;
            return selected.future;
          },
          prepare: (value) {
            received = value;
            return prepared.future;
          },
        ),
      );
      final button = find.byKey(const ValueKey('backup-import-button'));
      await tester.tap(button);
      await tester.tap(button);
      await tester.pump();
      expect(picks, 1);
      expect(received, isNull);
      expect(tester.widget<OutlinedButton>(button).onPressed, isNull);
      selected.complete(bytes);
      await tester.pump();
      expect(received, same(bytes));
      expect(tester.widget<OutlinedButton>(button).onPressed, isNull);
      prepared.complete();
      await tester.pumpAndSettle();
      expect(tester.widget<OutlinedButton>(button).onPressed, isNotNull);
    },
  );

  testWidgets(
    'cancelled picker preserves the current player without an error',
    (tester) async {
      var preparations = 0;
      await tester.pumpWidget(
        _host(pick: () async => null, prepare: (_) async => preparations++),
      );
      await tester.tap(find.byKey(const ValueKey('backup-import-button')));
      await tester.pumpAndSettle();
      expect(preparations, 0);
      expect(find.byKey(const ValueKey('backup-import-error')), findsNothing);
      expect(find.text('选择备份并预览'), findsOneWidget);
    },
  );

  testWidgets('unmounted picker completion cannot start a restore', (
    tester,
  ) async {
    final selected = Completer<Uint8List?>();
    var preparations = 0;
    await tester.pumpWidget(
      _host(pick: () => selected.future, prepare: (_) async => preparations++),
    );
    await tester.tap(find.byKey(const ValueKey('backup-import-button')));
    await tester.pumpWidget(const SizedBox());
    selected.complete(Uint8List.fromList([1]));
    await tester.pump();
    expect(preparations, 0);
    expect(tester.takeException(), isNull);
  });

  testWidgets('picker errors are private and a retry can select again', (
    tester,
  ) async {
    var picks = 0;
    await tester.pumpWidget(
      _host(
        pick: () async {
          if (++picks == 1) throw StateError('content://private/token=secret');
          return null;
        },
        prepare: (_) async {},
      ),
    );
    final button = find.byKey(const ValueKey('backup-import-button'));
    await tester.tap(button);
    await tester.pumpAndSettle();
    expect(find.text('备份暂时无法预览，请检查文件后重试。'), findsOneWidget);
    expect(find.textContaining('secret'), findsNothing);
    await tester.tap(button);
    await tester.pumpAndSettle();
    expect(picks, 2);
    expect(find.byKey(const ValueKey('backup-import-error')), findsNothing);
  });

  testWidgets(
    'invalid archives show the bounded codec message without confirmation',
    (tester) async {
      await tester.pumpWidget(
        _host(
          pick: () async => Uint8List.fromList([1]),
          prepare: (_) async => throw const BackupArchiveException(
            BackupArchiveFailure.checksumMismatch,
          ),
        ),
      );
      await tester.tap(find.byKey(const ValueKey('backup-import-button')));
      await tester.pumpAndSettle();
      expect(find.text('备份校验失败，文件可能已损坏'), findsOneWidget);
      expect(find.text('确认恢复'), findsNothing);
    },
  );

  for (final width in [375.0, 1280.0]) {
    for (final theme in [AppTheme.light, AppTheme.dark]) {
      testWidgets(
        'import panel fits $width ${theme.brightness.name} at large text',
        (tester) async {
          tester.view.devicePixelRatio = 1;
          tester.view.physicalSize = Size(width, 812);
          addTearDown(tester.view.resetDevicePixelRatio);
          addTearDown(tester.view.resetPhysicalSize);
          tester.platformDispatcher.textScaleFactorTestValue = 1.5;
          addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
          await tester.pumpWidget(
            _host(theme: theme, pick: () async => null, prepare: (_) async {}),
          );
          await tester.pumpAndSettle();
          expect(find.text('选择备份并预览'), findsOneWidget);
          expect(tester.takeException(), isNull);
        },
      );
    }
  }
}
