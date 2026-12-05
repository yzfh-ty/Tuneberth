import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:tuneberth/features/library/data/local_content_hasher.dart';
import 'package:tuneberth/features/library/data/local_library_scanner.dart';
import 'package:tuneberth/features/library/data/local_metadata_reader.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';

void main() {
  late Directory directory;
  late _RecordingHasher hasher;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp(
      'tuneberth_offline_scan_',
    );
    hasher = _RecordingHasher();
  });

  tearDown(() => directory.delete(recursive: true));

  Future<File> audio(String relativePath) async {
    final file = File(p.join(directory.path, relativePath));
    await file.parent.create(recursive: true);
    return file.writeAsBytes([1, 2, 3, 4]);
  }

  LocalLibraryScanner scanner(List<String> Function() excluded) =>
      LocalLibraryScanner(
        metadataReader: LocalMetadataReader(),
        contentHasher: hasher,
        excludedDirectories: excluded,
      );

  test(
    'a parent scan excludes managed bodies and keeps ordinary music',
    () async {
      final managed = Directory(p.join(directory.path, 'offline_audio'));
      await audio(p.join('offline_audio', '${'a' * 64}.flac'));
      await audio(
        p.join('offline_audio', 'migration-recovery', 'recovered.mp3'),
      );
      final ordinary = await audio(p.join('albums', 'ordinary.mp3'));
      final similarSibling = await audio(
        p.join('offline_audio_extra', 'ordinary.flac'),
      );
      final reader = scanner(() => [managed.path]);
      var countedAudio = -1;

      final tracks = await reader.scanFolders([
        directory.path,
      ], onProgress: (scanned, _) => countedAudio = scanned);

      expect(tracks.map((track) => track.filePath).toSet(), {
        ordinary.path,
        similarSibling.path,
      });
      expect(hasher.paths.toSet(), {ordinary.path, similarSibling.path});
      expect(countedAudio, 2);
      expect(
        tracks.every((track) => track.sourceType == MusicSourceType.local),
        isTrue,
      );
    },
  );

  test('directly selected managed roots and their children produce no local identities', () async {
    final managed = Directory(p.join(directory.path, 'offline_audio'));
    final nested = Directory(p.join(managed.path, 'recovery'));
    await audio(p.join('offline_audio', '${'b' * 64}.flac'));
    await audio(p.join('offline_audio', 'recovery', 'copy.mp3'));
    final reader = scanner(() => [managed.path]);

    final tracks = await reader.scanFolders([managed.path, nested.path]);

    expect(tracks, isEmpty);
    expect(
      hasher.paths,
      isEmpty,
      reason: 'excluded audio must never be opened',
    );
  });

  test(
    'one scanner refreshes active pending and retained exclusions on each scan',
    () async {
      final active = await audio(p.join('active', 'active.mp3'));
      final pending = await audio(p.join('pending', 'pending.mp3'));
      final retained = await audio(p.join('retained', 'retained.mp3'));
      final ordinary = await audio(p.join('albums', 'ordinary.mp3'));
      var roots = [active.parent.path];
      var providerCalls = 0;
      final reader = scanner(() {
        providerCalls++;
        return roots;
      });

      final before = await reader.scanFolders([directory.path]);
      expect(before.map((track) => track.filePath).toSet(), {
        pending.path,
        retained.path,
        ordinary.path,
      });
      hasher.paths.clear();
      roots = [active.parent.path, pending.parent.path, retained.parent.path];

      final after = await reader.scanFolders([directory.path]);

      expect(after.map((track) => track.filePath), [ordinary.path]);
      expect(hasher.paths, [ordinary.path]);
      expect(providerCalls, 2);
    },
  );

  test(
    'cached managed rows are omitted while normal cached music survives',
    () async {
      final managed = await audio(p.join('offline_audio', 'download.mp3'));
      final ordinary = await audio(p.join('albums', 'ordinary.mp3'));
      var roots = <String>[];
      final reader = scanner(() => roots);
      final before = await reader.scanFolders([directory.path]);
      expect(before, hasLength(2));
      final normalId = before
          .singleWhere((track) => track.filePath == ordinary.path)
          .id;
      roots = [managed.parent.path];
      hasher.paths.clear();

      final after = await reader.scanFolders(
        [directory.path],
        existingById: {for (final track in before) track.id: track},
      );

      expect(after.single.id, normalId);
      expect(after.single.filePath, ordinary.path);
      expect(
        hasher.paths,
        isEmpty,
        reason: 'normal cache fingerprint is unchanged',
      );
    },
  );

  test(
    'a missing pending target does not block scanning ordinary music',
    () async {
      final ordinary = await audio(p.join('albums', 'ordinary.mp3'));
      final missing = p.join(directory.path, 'pending', 'not-created');
      final reader = scanner(() => [missing]);

      final tracks = await reader.scanFolders([directory.path]);

      expect(tracks.single.filePath, ordinary.path);
      expect(await Directory(missing).exists(), isFalse);
    },
  );
}

final class _RecordingHasher extends LocalContentHasher {
  final paths = <String>[];

  @override
  Future<String> hashFile(File file, {void Function()? checkCancelled}) {
    paths.add(file.path);
    return super.hashFile(file, checkCancelled: checkCancelled);
  }
}
