import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:tuneberth/app/app_dependencies.dart';
import 'package:tuneberth/core/storage/music_database.dart';
import 'package:tuneberth/features/offline/data/offline_download_manager.dart';
import 'package:tuneberth/features/playback/data/media_kit_playback_engine.dart';

void main() {
  test(
    'download storage failure cannot prevent engine and database cleanup',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'tuneberth-offline-cleanup-',
      );
      final manager = OfflineDownloadManager(
        directory: directory,
        accountId: () => null,
        sessionEpoch: () => 0,
        resolveSource: (_, _) => throw StateError('Network must not be used'),
      );
      final database = await MusicDatabase.openInMemory();
      final engine = _CleanupEngine();
      final dependencies = AppDependencies.createInMemory(
        offlineDownloads: manager,
        playbackEngine: engine,
        database: database,
      );
      addTearDown(() async {
        try {
          await manager.close();
        } catch (_) {
          // This test intentionally makes manifest replacement impossible.
        }
        await directory.delete(recursive: true);
      });
      await manager.initialize();
      await Directory(p.join(directory.path, 'manifest.json.tmp')).create();

      await expectLater(dependencies.dispose(), completes);

      expect(engine.wasDisposed, isTrue);
      await expectLater(database.getAllTracks(), throwsA(anything));
    },
  );
}

class _CleanupEngine extends NoopPlaybackEngine {
  bool wasDisposed = false;

  @override
  Future<void> dispose() async {
    wasDisposed = true;
    await super.dispose();
  }
}
