import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:tuneberth/features/library/data/local_content_hasher.dart';
import 'package:tuneberth/features/library/data/local_library_scanner.dart';
import 'package:tuneberth/features/library/data/local_metadata_reader.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';

void main() {
  late Directory directory;
  late File audio;
  late _CountingHasher hasher;
  late LocalLibraryScanner scanner;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp(
      'tuneberth_content_hash_',
    );
    audio = File(p.join(directory.path, 'Song.mp3'));
    hasher = _CountingHasher();
    scanner = LocalLibraryScanner(
      metadataReader: LocalMetadataReader(),
      contentHasher: hasher,
    );
  });

  tearDown(() => directory.delete(recursive: true));

  Future<MusicTrack> scan({MusicTrack? cached}) async {
    return (await scanner.scanFolders([
      directory.path,
    ], existingById: cached == null ? const {} : {cached.id: cached})).single;
  }

  test(
    'a known content digest is independent of the audio path identity',
    () async {
      await audio.writeAsString('abc');
      final track = await scan();
      expect(track.sha1, 'a9993e364706816aba3e25717850c26c9cd0d89d');
      expect(track.id, isNot('local:${track.sha1}'));

      final moved = await audio.rename(p.join(directory.path, 'Renamed.mp3'));
      final renamedTrack = await scan();
      expect(renamedTrack.sha1, track.sha1);
      expect(renamedTrack.id, isNot(track.id));
      expect(renamedTrack.filePath, moved.path);
    },
  );

  test(
    'chunked hashing produces the full digest with a bounded buffer',
    () async {
      final bytes = List<int>.generate(256 * 1024 + 17, (index) => index % 251);
      await audio.writeAsBytes(bytes);
      var checks = 0;
      final digest = await const LocalContentHasher(chunkSize: 4096)
          .hashFile(audio, checkCancelled: () => checks++);
      expect(digest, sha1.convert(bytes).toString());
      expect(checks, greaterThan(128));
    },
  );

  test('empty files have the standard empty SHA-1', () async {
    await audio.writeAsBytes([]);
    expect(
      await const LocalContentHasher().hashFile(audio),
      'da39a3ee5e6b4b0d3255bfef95601890afd80709',
    );
  });

  test(
    'unchanged files reuse a digest even when metadata remains unreadable',
    () async {
      await audio.writeAsString('abc');
      final original = await scan();
      expect(original.metadataLoaded, isFalse);
      expect(hasher.calls, 1);

      final cached = await scan(cached: original);
      expect(cached.sha1, original.sha1);
      expect(hasher.calls, 1);
    },
  );

  test('old cached rows without a digest are backfilled without losing tags or lyrics', () async {
    await audio.writeAsString('abc');
    final original = await scan();
    final oldRow = original.copyWith(
      sha1: '',
      metadataLoaded: true,
      title: 'Cached title',
      lyrics: 'Cached embedded lyrics',
      coverPath: 'cached-cover.jpg',
    );

    final backfilled = await scan(cached: oldRow);
    expect(backfilled.sha1, original.sha1);
    expect(backfilled.title, oldRow.title);
    expect(backfilled.lyrics, oldRow.lyrics);
    expect(backfilled.coverPath, oldRow.coverPath);
    expect(hasher.calls, 2);
    await scan(cached: backfilled);
    expect(hasher.calls, 2);
  });

  test('a modified file recomputes its digest', () async {
    await audio.writeAsString('abc');
    final original = await scan();
    final stat = await audio.stat();
    await audio.writeAsString('xyz');
    await audio.setLastModified(stat.modified.add(const Duration(seconds: 2)));

    final updated = await scan(cached: original);
    expect(updated.sha1, sha1.convert('xyz'.codeUnits).toString());
    expect(updated.sha1, isNot(original.sha1));
    expect(hasher.calls, 2);
  });

  test(
    'same-second equal-size edits invalidate the microsecond fingerprint',
    () async {
      await audio.writeAsString('abc');
      await audio.setLastModified(
        DateTime.fromMicrosecondsSinceEpoch(1730000000100000),
      );
      final original = await scan();
      final stat = await audio.stat();
      await audio.writeAsString('xyz');
      await audio.setLastModified(
        stat.modified.add(const Duration(microseconds: 1000)),
      );

      final updated = await scan(cached: original);

      expect(updated.modifiedAt, original.modifiedAt);
      expect(updated.fileModifiedMicros, isNot(original.fileModifiedMicros));
      expect(updated.sha1, sha1.convert('xyz'.codeUnits).toString());
      expect(hasher.calls, 2);
    },
  );

  test(
    'legacy rows without a precise fingerprint are hashed once then reused',
    () async {
      await audio.writeAsString('abc');
      final original = await scan();
      final legacy = original.copyWith(fileModifiedMicros: 0);

      final upgraded = await scan(cached: legacy);
      expect(upgraded.sha1, original.sha1);
      expect(upgraded.fileModifiedMicros, greaterThan(0));
      expect(hasher.calls, 2);

      await scan(cached: upgraded);
      expect(hasher.calls, 2);
    },
  );

  test(
    'a changed file size recomputes a digest even with the original timestamp',
    () async {
      await audio.writeAsString('abc');
      final original = await scan();
      final stat = await audio.stat();
      await audio.writeAsString('abcd');
      await audio.setLastModified(stat.modified);

      final updated = await scan(cached: original);
      expect(updated.sha1, sha1.convert('abcd'.codeUnits).toString());
      expect(hasher.calls, 2);
    },
  );

  test('cancelling between chunks closes the file handle', () async {
    await audio.writeAsBytes(List<int>.filled(100, 7));
    var checks = 0;
    await expectLater(
      const LocalContentHasher(chunkSize: 4).hashFile(
        audio,
        checkCancelled: () {
          if (++checks == 6) throw StateError('Cancelled');
        },
      ),
      throwsStateError,
    );
    final renamed = await audio.rename(p.join(directory.path, 'Closed.mp3'));
    expect(await renamed.length(), 100);
  });

  test(
    'read failures propagate instead of returning a partial digest',
    () async {
      await expectLater(
        const LocalContentHasher().hashFile(audio),
        throwsA(isA<FileSystemException>()),
      );
    },
  );

  test('a file changed during scanning is rejected', () async {
    await audio.writeAsString('abc');
    final changingScanner = LocalLibraryScanner(
      metadataReader: LocalMetadataReader(),
      contentHasher: _ChangingHasher(),
    );
    await expectLater(
      changingScanner.scanFolders([directory.path]),
      throwsA(isA<FileSystemException>()),
    );
  });
}

class _CountingHasher extends LocalContentHasher {
  int calls = 0;

  @override
  Future<String> hashFile(File file, {void Function()? checkCancelled}) {
    calls++;
    return super.hashFile(file, checkCancelled: checkCancelled);
  }
}

class _ChangingHasher extends LocalContentHasher {
  @override
  Future<String> hashFile(File file, {void Function()? checkCancelled}) async {
    final digest = await super.hashFile(file, checkCancelled: checkCancelled);
    await file.writeAsString('changed while scanning', mode: FileMode.append);
    return digest;
  }
}
