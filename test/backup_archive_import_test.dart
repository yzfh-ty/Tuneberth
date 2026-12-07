import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/core/backup/backup_archive.dart';
import 'package:tuneberth/core/backup/backup_archive_import.dart';

const _channel = MethodChannel(BackupArchiveImporter.channelName);

Matcher _failure(BackupArchiveImportFailure reason) =>
    isA<BackupArchiveImportException>().having(
      (error) => error.reason,
      'reason',
      reason,
    );

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() {
    binding.defaultBinaryMessenger.setMockMethodCallHandler(_channel, null);
  });

  BackupArchiveImporter desktop(
    BackupArchivePicker picker, {
    int maxBytes = 4,
  }) => BackupArchiveImporter(
    picker: picker,
    isAndroid: false,
    maxBytes: maxBytes,
  );

  test('dismissal does not open a byte source', () async {
    final importer = desktop(() async => null);
    expect(await importer.pickBackupArchive(), isNull);
  });

  test('returns exact undecoded bytes including an empty archive', () async {
    final importer = desktop(
      () async => BackupArchiveSelection(
        length: 4,
        openRead: () => Stream.fromIterable([
          [0, 255],
          [1, 2],
        ]),
      ),
    );
    expect(await importer.pickBackupArchive(), [0, 255, 1, 2]);
    final empty = desktop(
      () async => BackupArchiveSelection(
        length: 0,
        openRead: () => const Stream.empty(),
      ),
    );
    expect(await empty.pickBackupArchive(), isEmpty);
  });

  test('rejects known oversize before opening a reader', () async {
    var opened = false;
    final importer = desktop(
      () async => BackupArchiveSelection(
        length: 5,
        openRead: () {
          opened = true;
          return const Stream.empty();
        },
      ),
    );
    await expectLater(
      importer.pickBackupArchive(),
      throwsA(_failure(BackupArchiveImportFailure.tooLarge)),
    );
    expect(opened, isFalse);
  });

  for (final hint in <int?>[null, -1, 1]) {
    test(
      'cancels growing stream at first excess chunk with size hint $hint',
      () async {
        final subscribed = Completer<void>();
        final cancelled = Completer<void>();
        final controller = StreamController<List<int>>(
          onListen: subscribed.complete,
          onCancel: cancelled.complete,
        );
        final importer = desktop(
          () async => BackupArchiveSelection(
            length: hint,
            openRead: () => controller.stream,
          ),
        );
        final failed = expectLater(
          importer.pickBackupArchive(),
          throwsA(_failure(BackupArchiveImportFailure.tooLarge)),
        );
        await subscribed.future;
        controller.add([1, 2, 3, 4]);
        controller.add([5]);
        await failed;
        expect(cancelled.isCompleted, isTrue);
        await controller.close();
      },
    );
  }

  test(
    'copies streamed chunks before a producer can reuse their buffer',
    () async {
      final buffer = Uint8List.fromList([1, 2]);
      Stream<List<int>> bytes() async* {
        yield buffer;
        buffer.setAll(0, [3, 4]);
        yield buffer;
      }

      final importer = desktop(
        () async => BackupArchiveSelection(length: null, openRead: bytes),
      );
      expect(await importer.pickBackupArchive(), [1, 2, 3, 4]);
    },
  );

  test(
    'same importer shares one accepted picker and permits retry afterward',
    () async {
      final first = Completer<BackupArchiveSelection?>();
      var picks = 0;
      final importer = desktop(() {
        picks++;
        return picks == 1 ? first.future : Future.value(null);
      });
      final operation = importer.pickBackupArchive();
      expect(identical(importer.pickBackupArchive(), operation), isTrue);
      expect(picks, 1);
      first.completeError(StateError('/private/provider?token=secret'));
      await expectLater(
        operation,
        throwsA(_failure(BackupArchiveImportFailure.unavailable)),
      );
      expect(await importer.pickBackupArchive(), isNull);
      expect(picks, 2);
    },
  );

  test('provider stream errors expose only the fixed public message', () async {
    final importer = desktop(
      () async => BackupArchiveSelection(
        length: null,
        openRead: () => Stream.error(
          StateError('content://provider/secret?access_token=secret'),
        ),
      ),
    );
    try {
      await importer.pickBackupArchive();
      fail('Expected a sanitized import failure');
    } on BackupArchiveImportException catch (error) {
      expect(error.message, '备份文件未能读取，请重新选择后重试');
      expect(error.toString(), error.message);
    }
  });

  test(
    'Android uses its bounded provider adapter instead of desktop cache copy',
    () async {
      final calls = <MethodCall>[];
      binding.defaultBinaryMessenger.setMockMethodCallHandler(_channel, (
        call,
      ) async {
        calls.add(call);
        return Uint8List.fromList([0, 1, 2, 3]);
      });
      final importer = BackupArchiveImporter(
        isAndroid: true,
        maxBytes: 4,
        picker: () => throw StateError('Desktop picker must not run'),
      );
      expect(await importer.pickBackupArchive(), [0, 1, 2, 3]);
      expect(calls.single.method, 'pickBackupArchive');
      expect(calls.single.arguments, {'maxBytes': 4});
    },
  );

  test('Android dismissal returns null', () async {
    binding.defaultBinaryMessenger.setMockMethodCallHandler(
      _channel,
      (_) async => null,
    );
    expect(
      await BackupArchiveImporter(isAndroid: true).pickBackupArchive(),
      isNull,
    );
  });

  for (final code in [
    'BACKUP_TOO_LARGE',
    'PICKER_BUSY',
    'ACTIVITY_DETACHED',
    'READ_FAILED',
  ]) {
    test('Android $code has a fixed public error', () async {
      binding.defaultBinaryMessenger.setMockMethodCallHandler(_channel, (
        _,
      ) async {
        throw PlatformException(
          code: code,
          message: 'content://secret/provider?token=secret',
        );
      });
      final expected = switch (code) {
        'BACKUP_TOO_LARGE' => BackupArchiveImportFailure.tooLarge,
        'PICKER_BUSY' => BackupArchiveImportFailure.busy,
        _ => BackupArchiveImportFailure.unavailable,
      };
      await expectLater(
        BackupArchiveImporter(isAndroid: true).pickBackupArchive(),
        throwsA(_failure(expected)),
      );
    });
  }

  test(
    'Android malformed or oversize success is rejected independently',
    () async {
      Object value = [1, 2];
      binding.defaultBinaryMessenger.setMockMethodCallHandler(
        _channel,
        (_) async => value,
      );
      final importer = BackupArchiveImporter(isAndroid: true, maxBytes: 4);
      await expectLater(
        importer.pickBackupArchive(),
        throwsA(_failure(BackupArchiveImportFailure.unavailable)),
      );
      value = Uint8List(5);
      await expectLater(
        importer.pickBackupArchive(),
        throwsA(_failure(BackupArchiveImportFailure.tooLarge)),
      );
    },
  );

  test('limits cannot relax the archive codec maximum', () {
    for (final limit in [0, -1, BackupArchiveCodec.maxArchiveBytes + 1]) {
      expect(() => BackupArchiveImporter(maxBytes: limit), throwsArgumentError);
    }
  });
}
