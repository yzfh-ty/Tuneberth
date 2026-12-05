import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:tuneberth/features/library/data/local_content_hasher.dart';
import 'package:tuneberth/features/library/data/local_library_scanner.dart';
import 'package:tuneberth/features/library/data/local_metadata_reader.dart';
import 'package:tuneberth/features/library/domain/library_collections.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';

final class _CountingReader extends LocalMetadataReader {
  int fullReads = 0;
  int refreshes = 0;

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

  @override
  Future<MusicTrack> refreshLyrics({
    required File file,
    required MusicTrack cached,
  }) {
    refreshes++;
    return super.refreshLyrics(file: file, cached: cached);
  }
}

final class _CountingHasher extends LocalContentHasher {
  int calls = 0;

  @override
  Future<String> hashFile(File file, {void Function()? checkCancelled}) {
    calls++;
    return super.hashFile(file, checkCancelled: checkCancelled);
  }
}

void main() {
  late Directory directory;
  late _CountingReader reader;
  late _CountingHasher hasher;
  late LocalLibraryScanner scanner;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp(
      'tuneberth_album_artist_',
    );
    reader = _CountingReader();
    hasher = _CountingHasher();
    scanner = LocalLibraryScanner(
      metadataReader: reader,
      contentHasher: hasher,
    );
  });

  tearDown(() => directory.delete(recursive: true));

  Future<File> writeTrack(
    String name, {
    String artist = 'Track artist',
    String? albumArtist = 'Various Artists',
    int trackNumber = 1,
    String lyrics = 'Embedded lyrics',
  }) async {
    final file = File(p.join(directory.path, '$name.flac'));
    await file.writeAsBytes(
      _flacMetadata(
        title: name,
        artist: artist,
        albumArtist: albumArtist,
        trackNumber: trackNumber,
        lyrics: lyrics,
      ),
    );
    return file;
  }

  Future<List<MusicTrack>> scan([List<MusicTrack> cached = const []]) =>
      scanner.scanFolders(
        [directory.path],
        existingById: {for (final track in cached) track.id: track},
      );

  test(
    'real local compilation tags group different performers into one album',
    () async {
      await writeTrack(
        'First',
        artist: 'First performer',
        albumArtist: '  Various Artists  ',
        trackNumber: 2,
      );
      await writeTrack('Second', artist: 'Second performer');

      final tracks = await scan();
      expect(tracks.every((track) => track.metadataLoaded), isTrue);
      expect(
        tracks.map((track) => track.albumArtist),
        everyElement('Various Artists'),
      );
      expect(tracks.map((track) => track.artist).toSet(), {
        'First performer',
        'Second performer',
      });
      final collections = LibraryCollections.fromTracks(tracks);
      expect(collections.albums, hasLength(1));
      expect(collections.albums.single.title, 'Shared compilation');
      expect(collections.albums.single.artistName, 'Various Artists');
      expect(collections.albums.single.tracks.map((track) => track.title), [
        'Second',
        'First',
      ]);
      expect(collections.artists.map((artist) => artist.name).toSet(), {
        'Various Artists',
        'First performer',
        'Second performer',
      });
      expect(reader.fullReads, 2);
      expect(hasher.calls, 2);
    },
  );

  test('unchanged legacy rows repair album grouping without full reads or rehashes', () async {
    await writeTrack('First', artist: 'First performer');
    await writeTrack('Second', artist: 'Second performer', trackNumber: 2);
    final original = await scan();
    final legacy = [
      for (final track in original)
        track.copyWith(
          albumArtist: '',
          title: 'Cached ${track.title}',
          coverPath: 'cached-cover.png',
          artwork: Uri.file('cached-cover.png'),
        ),
    ];
    expect(LibraryCollections.fromTracks(legacy).albums, hasLength(2));

    var refreshed = await scan(legacy);

    expect(
      refreshed.every((track) => track.albumArtist == 'Various Artists'),
      isTrue,
    );
    expect(LibraryCollections.fromTracks(refreshed).albums, hasLength(1));
    for (final track in refreshed) {
      final cached = legacy.singleWhere((item) => item.id == track.id);
      expect(track.title, cached.title);
      expect(track.artist, cached.artist);
      expect(track.album, cached.album);
      expect(track.coverPath, cached.coverPath);
      expect(track.artwork, cached.artwork);
      expect(track.sha1, cached.sha1);
      expect(track.fileSize, cached.fileSize);
      expect(track.fileModifiedMicros, cached.fileModifiedMicros);
      expect(track.metadataLoaded, isTrue);
    }
    refreshed = await scan(refreshed);
    expect(LibraryCollections.fromTracks(refreshed).albums, hasLength(1));
    expect(reader.fullReads, 2);
    expect(reader.refreshes, 4);
    expect(hasher.calls, 2);
  });

  for (final removedValue in <String?>[null, '   ']) {
    test(
      '${removedValue == null ? 'removed' : 'blank'} album artist clears the cache while preserving other fields',
      () async {
        final audio = await writeTrack('Song', artist: 'Original performer');
        final original = (await scan()).single;
        final cached = original.copyWith(
          title: 'Cached title',
          artist: 'Cached performer',
          coverPath: 'cached-cover.png',
          artwork: Uri.file('cached-cover.png'),
        );
        await writeTrack(
          'Song',
          artist: 'Changed performer',
          albumArtist: removedValue,
        );

        final refreshed = await reader.refreshLyrics(
          file: audio,
          cached: cached,
        );

        expect(refreshed.albumArtist, isEmpty);
        expect(refreshed.title, 'Cached title');
        expect(refreshed.artist, 'Cached performer');
        expect(refreshed.album, cached.album);
        expect(refreshed.coverPath, cached.coverPath);
        expect(refreshed.artwork, cached.artwork);
        expect(refreshed.lyrics, cached.lyrics);
        expect(refreshed.sha1, cached.sha1);
        final album = LibraryCollections.fromTracks([refreshed]).albums.single;
        expect(album.artistName, 'Cached performer');
        expect(reader.fullReads, 1);
        expect(hasher.calls, 1);
      },
    );
  }

  test('a changed album artist refreshes alongside lyrics without replacing cached metadata', () async {
    final audio = await writeTrack('Song');
    final cached = (await scan()).single.copyWith(
      title: 'Preserve title',
      coverPath: 'preserve-cover.png',
    );
    await writeTrack(
      'Song',
      albumArtist: 'New album owner',
      lyrics: 'New lyrics',
    );

    final refreshed = await reader.refreshLyrics(file: audio, cached: cached);

    expect(refreshed.albumArtist, 'New album owner');
    expect(refreshed.lyrics, 'New lyrics');
    expect(refreshed.title, 'Preserve title');
    expect(refreshed.coverPath, 'preserve-cover.png');
    expect(reader.fullReads, 1);
    expect(hasher.calls, 1);
  });

  test(
    'unreadable tags preserve the entire cached row including album artist',
    () async {
      final audio = await writeTrack('Song');
      final cached = (await scan()).single.copyWith(
        coverPath: 'cached-cover.png',
      );
      await audio.writeAsBytes([0, 0, 0, 0]);
      await File(p.setExtension(audio.path, '.lrc'))
          .writeAsString('New sidecar');

      final refreshed = await reader.refreshLyrics(file: audio, cached: cached);

      expect(refreshed, same(cached));
      expect(refreshed.albumArtist, 'Various Artists');
      expect(refreshed.lyrics, 'Embedded lyrics');
      expect(refreshed.coverPath, 'cached-cover.png');
    },
  );

  test(
    'absent album artists keep incremental scans on the existing light path',
    () async {
      final audio = await writeTrack('Song', albumArtist: null);
      final initialStat = await audio.stat();
      var cached = (await scan()).single;
      expect(cached.albumArtist, isEmpty);
      expect(cached.metadataLoaded, isTrue);
      for (var index = 0; index < 3; index++) {
        cached = (await scan([cached])).single;
        expect(cached.albumArtist, isEmpty);
      }
      final refreshed = await reader.refreshLyrics(file: audio, cached: cached);
      expect(refreshed, same(cached));
      expect(reader.fullReads, 1);
      expect(reader.refreshes, 4);
      expect(hasher.calls, 1);
      final finalStat = await audio.stat();
      expect(finalStat.size, initialStat.size);
      expect(finalStat.modified, initialStat.modified);
    },
  );
}

// Real FLAC STREAMINFO and Vorbis comments exercise the production parser;
// metadata tests do not need encoded audio frames or a native audio device.
List<int> _flacMetadata({
  required String title,
  required String artist,
  required String? albumArtist,
  required int trackNumber,
  required String lyrics,
}) {
  final streamInfo = Uint8List(34);
  ByteData.sublistView(streamInfo)
      .setUint64(10, (44100 << 44) | (1 << 41) | (15 << 36) | 441000);
  final vendor = utf8.encode('Tuneberth tests');
  final comments = [
    'TITLE=$title',
    'ARTIST=$artist',
    'ALBUM=Shared compilation',
    if (albumArtist != null) 'ALBUMARTIST=$albumArtist',
    'TRACKNUMBER=$trackNumber',
    'LYRICS=$lyrics',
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
