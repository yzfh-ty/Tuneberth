import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:tuneberth/core/auth/auth_session.dart';
import 'package:tuneberth/core/auth/token_store.dart';
import 'package:tuneberth/core/network/open115_client.dart';
import 'package:tuneberth/features/library/data/local_library_scanner.dart';
import 'package:tuneberth/features/library/data/local_metadata_reader.dart';
import 'package:tuneberth/features/library/data/local_path_identity.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/library/presentation/library_controller.dart';

void main() {
  test(
    'Windows identity ignores case and normalizes separators and segments',
    () {
      expect(
        LocalPathIdentity.normalize(
          r'C:\Music\..\Music\Album\Song.flac',
          windows: true,
        ),
        LocalPathIdentity.normalize('c:/music/album/song.flac', windows: true),
      );
      expect(
        LocalLibraryScanner.stableIdForPath(
          r'C:\Music\Song.flac',
          windows: true,
        ),
        LocalLibraryScanner.stableIdForPath(
          r'c:\music\song.flac',
          windows: true,
        ),
      );
    },
  );

  test('POSIX identity keeps differently cased files distinct', () {
    expect(
      LocalLibraryScanner.stableIdForPath('/music/Song.flac', windows: false),
      isNot(
        LocalLibraryScanner.stableIdForPath('/music/song.flac', windows: false),
      ),
    );
    expect(
      LocalPathIdentity.normalize('/music/../music/Song.flac', windows: false),
      '/music/Song.flac',
    );
  });

  test(
    'folder add and remove use the host case and normalization rules',
    () async {
      final client = Open115Client();
      final auth = AuthSession(
        tokenStore: InMemoryTokenStore(),
        client: client,
      );
      final controller = LibraryController(authSession: auth);
      addTearDown(client.dispose);
      addTearDown(auth.dispose);
      addTearDown(controller.dispose);
      final upper = p.join(Directory.systemTemp.path, 'Music', 'Album');
      final lower = p.join(Directory.systemTemp.path, 'Music', 'album');
      final alternate = p.join(
        Directory.systemTemp.path,
        'Music',
        'unused',
        '..',
        'Album',
      );

      await controller.addLocalFolder(upper);
      await controller.addLocalFolder(alternate);
      expect(controller.localFolders, [upper]);
      await controller.addLocalFolder(lower);
      expect(controller.localFolders.length, Platform.isWindows ? 1 : 2);
      await controller.removeLocalFolder(alternate);
      expect(controller.localFolders, Platform.isWindows ? isEmpty : [lower]);
    },
  );

  group('cached local lyrics', () {
    late Directory directory;
    late File audio;
    late File sidecar;
    late _CountingMetadataReader reader;
    late LocalLibraryScanner scanner;

    setUp(() async {
      directory = await Directory.systemTemp.createTemp(
        'tuneberth_incremental_',
      );
      audio = File(p.join(directory.path, 'Song.flac'));
      sidecar = File(p.setExtension(audio.path, '.lrc'));
      reader = _CountingMetadataReader();
      scanner = LocalLibraryScanner(metadataReader: reader);
    });

    tearDown(() => directory.delete(recursive: true));

    Future<MusicTrack> scan({MusicTrack? cached}) async {
      final tracks = await scanner.scanFolders([
        directory.path,
      ], existingById: cached == null ? const {} : {cached.id: cached});
      return tracks.single;
    }

    test(
      'legacy identity is matched by path and emitted with the corrected ID',
      () async {
        await audio.writeAsBytes(_flacMetadata());
        final original = await scan();
        final legacy = original.copyWith(
          id: 'local:legacy-case-folded',
          title: 'Cached title',
        );

        final refreshed = await scan(cached: legacy);

        expect(refreshed.id, original.id);
        expect(refreshed.title, 'Cached title');
        expect(reader.fullReads, 1);
      },
    );

    test('a legacy ID collision never reuses another file metadata', () async {
      await audio.writeAsBytes(_flacMetadata());
      final original = await scan();
      final unrelated = original.copyWith(
        filePath: p.join(directory.path, 'Different.flac'),
        title: 'Unrelated cached title',
      );

      final refreshed = await scan(cached: unrelated);

      expect(refreshed.title, 'Song');
      expect(reader.fullReads, 2);
    });

    test(
      'sidecar additions, edits and deletion refresh an unchanged audio row',
      () async {
        await audio.writeAsBytes(_flacMetadata());
        final originalStat = await audio.stat();
        var cached = await scan();
        expect(cached.metadataLoaded, isTrue);
        expect(cached.lyrics, isEmpty);
        expect(reader.fullReads, 1);
        cached = cached.copyWith(
          title: 'Keep cached title',
          coverPath: 'cached-cover.jpg',
        );

        await sidecar.writeAsString('[00:01.00]First lyric');
        cached = await scan(cached: cached);
        expect(cached.lyrics, '[00:01.00]First lyric');
        expect(cached.title, 'Keep cached title');
        expect(cached.coverPath, 'cached-cover.jpg');

        await sidecar.writeAsString('[00:02.00]Edited lyric');
        cached = await scan(cached: cached);
        expect(cached.lyrics, '[00:02.00]Edited lyric');

        await sidecar.delete();
        cached = await scan(cached: cached);
        expect(cached.lyrics, isEmpty);
        expect(reader.fullReads, 1);
        final finalStat = await audio.stat();
        expect(finalStat.size, originalStat.size);
        expect(finalStat.modified, originalStat.modified);
      },
    );

    test('removing or editing a sidecar preserves embedded lyrics', () async {
      await audio.writeAsBytes(
        _flacMetadata(embeddedLyrics: '[00:01.00]Embedded'),
      );
      await sidecar.writeAsString('[00:01.00]External');
      var cached = await scan();
      expect(cached.metadataLoaded, isTrue);
      expect(cached.lyrics, '[00:01.00]Embedded');

      await sidecar.writeAsString('[00:02.00]External edit');
      cached = await scan(cached: cached);
      expect(cached.lyrics, '[00:01.00]Embedded');
      await sidecar.delete();
      cached = await scan(cached: cached);
      expect(cached.lyrics, '[00:01.00]Embedded');
      expect(reader.fullReads, 1);
    });

    test(
      'failed lyric reparsing retains previously cached embedded lyrics',
      () async {
        await audio.writeAsBytes(_flacMetadata(embeddedLyrics: 'Embedded'));
        final originalStat = await audio.stat();
        final cached = await scan();
        await audio.writeAsBytes(List<int>.filled(originalStat.size, 0));
        await audio.setLastModified(originalStat.modified);

        final refreshed = await scan(cached: cached);
        expect(refreshed.lyrics, 'Embedded');
        expect(reader.fullReads, 1);
      },
    );

    test(
      'case-sensitive files are both scanned',
      () async {
        await File(p.join(directory.path, 'UPPER.mp3')).writeAsBytes([1, 2, 3]);
        await File(p.join(directory.path, 'upper.mp3')).writeAsBytes([1, 2, 3]);
        final tracks = await scanner.scanFolders([directory.path]);
        expect(tracks.length, 2);
        expect(tracks.map((track) => track.id).toSet().length, 2);
      },
      skip: Platform.isWindows ? 'Requires a case-sensitive filesystem' : false,
    );
  });
}

class _CountingMetadataReader extends LocalMetadataReader {
  int fullReads = 0;

  @override
  Future<MusicTrack> readTrack({
    required File file,
    required String stableId,
    required String sourceId,
    required int fileSize,
    required int modifiedAt,
    String sha1Digest = '',
  }) {
    fullReads++;
    return super.readTrack(
      file: file,
      stableId: stableId,
      sourceId: sourceId,
      fileSize: fileSize,
      modifiedAt: modifiedAt,
      sha1Digest: sha1Digest,
    );
  }
}

/// A FLAC header with real STREAMINFO and Vorbis-comment metadata. Audio frames
/// are unnecessary for testing the production metadata and lyrics reader.
List<int> _flacMetadata({String embeddedLyrics = ''}) {
  final streamInfo = Uint8List(34);
  ByteData.sublistView(streamInfo)
      .setUint64(10, (44100 << 44) | (1 << 41) | (15 << 36) | 441000);
  final vendor = utf8.encode('Tuneberth tests');
  final comments = [
    'TITLE=Song',
    'ARTIST=Artist',
    if (embeddedLyrics.isNotEmpty) 'LYRICS=$embeddedLyrics',
  ].map(utf8.encode).toList();
  final vorbis = BytesBuilder();
  void uint32(int value) {
    vorbis.add(
      (ByteData(4)..setUint32(0, value, Endian.little)).buffer.asUint8List(),
    );
  }

  uint32(vendor.length);
  vorbis.add(vendor);
  uint32(comments.length);
  for (final comment in comments) {
    uint32(comment.length);
    vorbis.add(comment);
  }
  final block = vorbis.takeBytes();
  return [
    ...ascii.encode('fLaC'),
    0,
    0,
    0,
    34,
    ...streamInfo,
    0x84,
    (block.length >> 16) & 0xff,
    (block.length >> 8) & 0xff,
    block.length & 0xff,
    ...block,
  ];
}
