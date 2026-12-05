import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tuneberth/core/backup/backup_archive.dart';
import 'package:tuneberth/core/backup/backup_archive_file_store.dart';
import 'package:tuneberth/core/backup/backup_export_service.dart';
import 'package:tuneberth/core/storage/app_preferences.dart';
import 'package:tuneberth/core/storage/music_database.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const store = BackupArchiveFileStore();
  late Directory directory;
  late MusicDatabase database;
  late AppPreferences preferences;
  late BackupExportService service;
  late File destination;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    directory = await Directory.systemTemp.createTemp('tuneberth-backup-file-');
    database = await MusicDatabase.openInMemory();
    preferences = await AppPreferences.load();
    service = BackupExportService(
      database: database,
      preferences: preferences,
      clock: () => DateTime.fromMillisecondsSinceEpoch(123456),
    );
    destination = File(p.join(directory.path, '我的备份 with spaces.tuneberth'));
  });

  tearDown(() async {
    await database.close();
    await directory.delete(recursive: true);
  });

  test('exports and replaces only complete decodable backup files', () async {
    await preferences.setVolume(0.4);
    await service.exportTo(destination);
    final first = await store.read(destination);
    expect(first.preferences.volume, 0.4);
    expect(first.sourceLibraryId, await database.getBackupLibraryId());
    await database.createPlaylist('新的空歌单');
    await preferences.setVolume(0.8);
    await service.exportTo(destination);
    final second = await store.read(destination);
    expect(second.preferences.volume, 0.8);
    expect(second.database.playlists.single.name, '新的空歌单');
    expect(
      await directory.list().map((item) => p.basename(item.path)).toList(),
      [p.basename(destination.path)],
    );
  });

  test(
    'invalid data leaves previous selected backup bytes unchanged',
    () async {
      await service.exportTo(destination);
      final originalBytes = await destination.readAsBytes();
      final valid = await service.capture();
      final invalid = BackupArchive(
        sourceLibraryId: 'invalid',
        createdAtMillis: valid.createdAtMillis,
        database: valid.database,
        preferences: valid.preferences,
      );
      await expectLater(
        store.write(destination, invalid),
        throwsA(isA<BackupArchiveException>()),
      );
      expect(await destination.readAsBytes(), originalBytes);
      expect(await directory.list().length, 1);
    },
  );

  test(
    'rename failure preserves destination and removes owned sibling',
    () async {
      final targetDirectory = Directory(destination.path);
      await targetDirectory.create();
      final marker = File(p.join(targetDirectory.path, 'keep.txt'));
      await marker.writeAsString('existing data');
      await expectLater(
        store.write(destination, await service.capture()),
        throwsA(isA<BackupArchiveFileException>()),
      );
      expect(await marker.readAsString(), 'existing data');
      expect(await directory.list().length, 1);
    },
  );

  test(
    'missing parent produces safe failure without creating directories',
    () async {
      final missing = File(
        p.join(directory.path, 'private-missing-parent', 'backup'),
      );
      await expectLater(
        store.write(missing, await service.capture()),
        throwsA(
          isA<BackupArchiveFileException>().having(
            (error) => error.toString(),
            'safe error',
            isNot(contains('private-missing-parent')),
          ),
        ),
      );
      expect(await directory.list().length, 0);
    },
  );

  test(
    'oversized file is rejected before decoding and handle is released',
    () async {
      final writer = await destination.open(mode: FileMode.write);
      await writer.truncate(BackupArchiveCodec.maxArchiveBytes + 1);
      await writer.close();
      await expectLater(
        store.read(destination),
        throwsA(isA<BackupArchiveFileException>()),
      );
      // Windows requires the read handle to close before this delete succeeds.
      await destination.delete();
      expect(await destination.exists(), isFalse);
    },
  );

  test('missing source is reported without a raw path', () async {
    await expectLater(
      store.read(destination),
      throwsA(
        isA<BackupArchiveFileException>().having(
          (error) => error.toString(),
          'safe error',
          isNot(contains(directory.path)),
        ),
      ),
    );
  });

  test('malformed file is rejected and read handle is released', () async {
    await destination.writeAsString('{"private-fixture":"invalid"}');
    await expectLater(
      store.read(destination),
      throwsA(isA<BackupArchiveException>()),
    );
    await destination.delete();
  });
}
