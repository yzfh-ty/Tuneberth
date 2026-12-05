import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/features/library/domain/library_collections.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';

void main() {
  group('LibraryCollections identities', () {
    test('empty snapshots expose empty lists and safe lookups', () {
      final collections = LibraryCollections.fromTracks(const []);

      expect(collections.isEmpty, isTrue);
      expect(collections.albums, isEmpty);
      expect(collections.artists, isEmpty);
      expect(collections.albumById('absent'), isNull);
      expect(collections.artistById('absent'), isNull);
    });

    test('repeated IDs keep the first track and its metadata', () {
      final first = _track('same', title: 'First', artist: 'First artist');
      final collections = LibraryCollections.fromTracks([
        first,
        first.copyWith(title: 'Later', artist: 'Later artist', album: 'Later'),
      ]);

      expect(collections.albums.single.tracks.single, same(first));
      expect(collections.artists.single.name, 'First artist');
      expect(collections.albums.single.trackCount, 1);
    });

    test('different source IDs are not merged again by title or content', () {
      final local = _track('local:same').copyWith(sha1: 'a' * 40);
      final cloud = local.copyWith(
        id: '115:same',
        sourceType: MusicSourceType.cloud115,
      );
      final offline = local.copyWith(
        id: 'offline:same',
        sourceType: MusicSourceType.offline,
      );
      final album = LibraryCollections.fromTracks([local, cloud, offline])
          .albums
          .single;

      expect(album.trackCount, 3);
      expect(
        album.tracks.map((track) => track.id),
        containsAll([local.id, cloud.id, offline.id]),
      );
    });

    test(
      'IDs normalize whitespace and case and are independent of ordering',
      () {
        final first = _track(
          'first',
          album: '  Night \t Drive ',
          artist: ' Sky \n Blue ',
        );
        final second = _track(
          'second',
          album: 'night drive',
          artist: 'sky blue',
        );
        final forward = LibraryCollections.fromTracks([first, second]);
        final reverse = LibraryCollections.fromTracks([second, first]);

        expect(forward.albums.single.id, reverse.albums.single.id);
        expect(forward.artists.single.id, reverse.artists.single.id);
        expect(
          forward.albums.single.id,
          matches(RegExp(r'^album:[0-9a-f]{64}$')),
        );
        expect(
          forward.artists.single.id,
          matches(RegExp(r'^artist:[0-9a-f]{64}$')),
        );
        expect(forward.albums.single.title, 'Night Drive');
        expect(forward.artists.single.name, 'Sky Blue');
        expect(
          forward.albumById(forward.albums.single.id),
          same(forward.albums.single),
        );
        expect(
          forward.artistById(forward.artists.single.id),
          same(forward.artists.single),
        );
      },
    );

    test('same album titles with different album artists stay separate', () {
      final collections = LibraryCollections.fromTracks([
        _track('one', albumArtist: 'Owner one', artist: 'Same performer'),
        _track('two', albumArtist: 'Owner two', artist: 'Same performer'),
      ]);

      expect(collections.albums, hasLength(2));
      expect(collections.albums.map((album) => album.artistName), [
        'Owner one',
        'Owner two',
      ]);
      expect(collections.albums.map((album) => album.id).toSet(), hasLength(2));
    });

    test('unknown album artist falls back to the performer', () {
      final collections = LibraryCollections.fromTracks([
        _track('one', albumArtist: ' Unknown Artist ', artist: 'Sky'),
        _track('two', albumArtist: '', artist: ' sky '),
      ]);

      expect(collections.albums.single.artistName, 'Sky');
      expect(collections.artists.single.trackCount, 2);
      expect(collections.albums.single.artistId, collections.artists.single.id);
    });

    test('unknown labels share the same unknown artist identity', () {
      final collections = LibraryCollections.fromTracks([
        for (final (index, label) in [
          '',
          ' Unknown ',
          'UNKNOWN ARTIST',
          '<unknown>',
          '未知',
          '未知艺术家',
          '未知歌手',
        ].indexed)
          _track('$index', artist: label),
      ]);

      expect(collections.artists.single.name, '未知艺术家');
      expect(collections.artists.single.isUnknownArtist, isTrue);
      expect(collections.artists.single.trackCount, 7);
    });

    test('structured IDs cannot collide through metadata delimiters', () {
      final collections = LibraryCollections.fromTracks([
        _track('one', artist: 'a|b', album: 'c'),
        _track('two', artist: 'a', album: 'b|c'),
        _track('three', artist: 'a:b', album: 'c'),
        _track('four', artist: 'a', album: 'b:c'),
      ]);

      expect(collections.albums, hasLength(4));
      expect(collections.albums.map((album) => album.id).toSet(), hasLength(4));
    });
  });

  group('unknown albums', () {
    test('known album metadata groups across original directories', () {
      final collections = LibraryCollections.fromTracks([
        _track('one', filePath: '/Music/one/a.flac'),
        _track('two', filePath: '/Music/two/b.flac'),
      ]);

      expect(collections.albums.single.trackCount, 2);
      expect(collections.albums.single.isUnknownAlbum, isFalse);
      expect(collections.albums.single.folderLabel, isNull);
    });

    test('Windows folders normalize case, separators, and dot segments', () {
      final collections = LibraryCollections.fromTracks([
        _unknown('one', filePath: r'C:\Music\Drafts\a.flac'),
        _unknown('two', filePath: r'c:/music/Other/../drafts/b.flac'),
        _unknown('three', filePath: r'C:\Music\Other\c.flac'),
        _unknown(
          'four',
          artist: 'Other artist',
          filePath: r'C:\Music\Drafts\d.flac',
        ),
      ]);

      expect(collections.albums, hasLength(3));
      final together = collections.albums.singleWhere(
        (album) => album.trackCount == 2,
      );
      expect(together.tracks.map((track) => track.id), ['one', 'two']);
      expect(together.folderLabel, 'Drafts');
      expect(together.title, '未知专辑');
      expect(together.isUnknownAlbum, isTrue);
    });

    test(
      'Windows file URIs and UNC folders share physical folder identity',
      () {
        final windows = LibraryCollections.fromTracks([
          _unknown('one', filePath: r'C:\Music\Drafts\a.flac'),
          _unknown('two', filePath: 'file:///C:/Music/Drafts/b.flac'),
        ]);
        final unc = LibraryCollections.fromTracks([
          _unknown('one', filePath: r'\\server\share\Drafts\a.flac'),
          _unknown('two', filePath: 'file://server/share/Drafts/b.flac'),
        ]);

        expect(windows.albums.single.trackCount, 2);
        expect(unc.albums.single.trackCount, 2);
      },
    );

    test('POSIX directory identities preserve case', () {
      final collections = LibraryCollections.fromTracks([
        _unknown('one', filePath: '/Music/Drafts/a.flac'),
        _unknown('two', filePath: 'file:///Music/Drafts/b.flac'),
        _unknown('three', filePath: '/Music/drafts/c.flac'),
      ]);

      expect(collections.albums, hasLength(2));
      expect(collections.albums.map((album) => album.trackCount), [2, 1]);
    });

    test('all supported unknown album labels use directory grouping', () {
      final collections = LibraryCollections.fromTracks([
        for (final (index, label) in [
          '',
          ' Unknown ',
          'UNKNOWN ALBUM',
          '<unknown>',
          '未知',
          '未知专辑',
        ].indexed)
          _track('$index', album: label, filePath: '/Music/Drafts/$index.flac'),
      ]);

      expect(collections.albums.single.trackCount, 6);
      expect(collections.albums.single.isUnknownAlbum, isTrue);
    });

    test('115 explicit parents group independently of display paths', () {
      final collections = LibraryCollections.fromTracks([
        _unknown(
          'one',
          cloud: true,
          parentId: '42',
          filePath: '/Drafts/a.flac',
        ),
        _unknown(
          'two',
          cloud: true,
          parentId: ' 42 ',
          filePath: '/Other/b.flac',
        ),
        _unknown(
          'three',
          cloud: true,
          parentId: '43',
          filePath: '/Drafts/c.flac',
        ),
      ]);

      expect(collections.albums, hasLength(2));
      expect(
        collections.albums
            .singleWhere((album) => album.trackCount == 2)
            .folderLabel,
        'Drafts',
      );
    });

    test('115 absolute paths are usable when no explicit parent is known', () {
      final collections = LibraryCollections.fromTracks([
        _unknown('one', cloud: true, filePath: '/Music/./Drafts/a.flac'),
        _unknown('two', cloud: true, filePath: '/Music/Drafts/b.flac'),
        _unknown('three', cloud: true, filePath: '/Other/Drafts/c.flac'),
      ]);

      expect(collections.albums, hasLength(2));
      expect(
        collections.albums.where((album) => album.trackCount == 2),
        hasLength(1),
      );
    });

    test('explicit native SAF parent URIs support opaque document IDs', () {
      const parent = 'content://provider/tree/root/document/opaque-parent-42';
      final collections = LibraryCollections.fromTracks([
        _unknown(
          'one',
          filePath: 'content://provider/tree/root/document/one',
          parentId: parent,
        ),
        _unknown(
          'two',
          filePath: 'content://provider/tree/root/document/two',
          parentId: parent,
        ),
        _unknown(
          'three',
          filePath: 'content://provider/tree/root/document/three',
          parentId: 'content://provider/tree/root/document/other-parent',
        ),
      ]);

      expect(collections.albums, hasLength(2));
      expect(
        collections.albums
            .singleWhere((album) => album.trackCount == 2)
            .folderLabel,
        '授权目录',
      );
    });

    test('SAF folder identity ignores grant route but preserves document ID', () {
      final collections = LibraryCollections.fromTracks([
        _unknown(
          'one',
          filePath: 'content://provider/document/one',
          parentId:
              'content://provider/tree/root/document/primary%3AMusic%2FDrafts',
        ),
        _unknown(
          'two',
          filePath: 'content://provider/document/two',
          parentId: 'content://provider/document/primary%3AMusic%2FDrafts',
        ),
      ]);

      expect(collections.albums.single.trackCount, 2);
      expect(collections.albums.single.folderLabel, 'Drafts');
    });

    test(
      'opaque SAF paths do not imply a parent from the tree or URI shape',
      () {
        final collections = LibraryCollections.fromTracks([
          _unknown(
            'one',
            filePath: 'content://provider/tree/root/document/Music%2Fone',
          ),
          _unknown(
            'two',
            filePath: 'content://provider/tree/root/document/Music%2Ftwo',
          ),
        ]);

        expect(collections.albums, hasLength(2));
      },
    );

    test('untrusted SAF parents leave each track independent', () {
      for (final parent in [
        'opaque-parent',
        'content://provider/tree/root',
        'content://provider/opaque-parent',
        'content://other/document/parent',
        'content://provider/document/parent?query=yes',
        'content://provider/document/parent#fragment',
      ]) {
        final collections = LibraryCollections.fromTracks([
          _unknown(
            'one',
            filePath: 'content://provider/document/one',
            parentId: parent,
          ),
          _unknown(
            'two',
            filePath: 'content://provider/document/two',
            parentId: parent,
          ),
        ]);

        expect(collections.albums, hasLength(2), reason: parent);
      }
    });

    test(
      'offline cache directories never stand in for original album folders',
      () {
        final collections = LibraryCollections.fromTracks([
          for (final id in ['one', 'two'])
            _unknown(
              id,
              filePath: '/cache/downloads/$id.flac',
              parentId: '42',
            ).copyWith(sourceType: MusicSourceType.offline),
        ]);

        expect(collections.albums, hasLength(2));
      },
    );

    test('missing, relative, and non-file paths leave tracks independent', () {
      for (final path in [
        '',
        'song.flac',
        'Drafts/song.flac',
        r'C:Drafts\song.flac',
        'https://example.test/Music/song.flac',
      ]) {
        final collections = LibraryCollections.fromTracks([
          _unknown('one', filePath: path),
          _unknown('two', filePath: path),
        ]);

        expect(collections.albums, hasLength(2), reason: path);
      }
      final cloud = LibraryCollections.fromTracks([
        _unknown('one', cloud: true),
        _unknown('two', cloud: true),
      ]);
      expect(cloud.albums, hasLength(2));
    });

    test('folder fallback IDs are stable when other tracks are added', () {
      final first = _unknown('one');
      final before = LibraryCollections.fromTracks([first]).albums.single.id;
      final after = LibraryCollections.fromTracks([_unknown('two'), first])
          .albums
          .singleWhere((album) => album.tracks.single.id == first.id)
          .id;

      expect(after, before);
    });
  });

  group('artist collections', () {
    test(
      'a guest sees the whole compilation but plays only credited tracks',
      () {
        final lead = _track(
          'lead',
          artist: 'Lead',
          albumArtist: 'Various Artists',
          number: 1,
        );
        final guest = _track(
          'guest',
          artist: 'Guest',
          albumArtist: 'Various Artists',
          number: 2,
        );
        final solo = _track('solo', artist: 'Guest', album: 'Solo');
        final collections = LibraryCollections.fromTracks([guest, solo, lead]);
        final compilation = collections.albums.singleWhere(
          (album) => album.title == 'Album',
        );
        final guestArtist = collections.artists.singleWhere(
          (artist) => artist.name == 'Guest',
        );
        final albumArtist = collections.artists.singleWhere(
          (artist) => artist.name == 'Various Artists',
        );

        expect(compilation.tracks.map((track) => track.id), ['lead', 'guest']);
        expect(guestArtist.albumCount, 2);
        expect(guestArtist.albums, contains(same(compilation)));
        expect(guestArtist.tracks.map((track) => track.id), ['guest', 'solo']);
        expect(guestArtist.trackCount, 2);
        expect(albumArtist.tracks.map((track) => track.id), ['lead', 'guest']);
        expect(albumArtist.albumCount, 1);
        expect(compilation.artistId, albumArtist.id);
      },
    );

    test('performer credits are not arbitrarily split into people', () {
      final collections = LibraryCollections.fromTracks([
        _track('one', artist: 'Earth, Wind & Fire'),
        _track('two', artist: 'Singer feat. Guest', album: 'Duet'),
        _track('three', artist: 'A / B; C', album: 'Together'),
      ]);

      expect(collections.artists.map((artist) => artist.name), [
        'A / B; C',
        'Earth, Wind & Fire',
        'Singer feat. Guest',
      ]);
    });

    test(
      'same album artist and performer do not duplicate tracks or albums',
      () {
        final collections = LibraryCollections.fromTracks([
          _track('one', artist: 'Sky', albumArtist: ' SKY '),
          _track('two', artist: 'sky', albumArtist: 'Sky'),
        ]);

        expect(collections.artists.single.trackCount, 2);
        expect(collections.artists.single.albumCount, 1);
      },
    );
  });

  group('ordering and summary metadata', () {
    test(
      'disc defaults to one, then track sorts known numbers before unknown',
      () {
        final collections = LibraryCollections.fromTracks([
          _track('d2-unknown', disc: 2, number: 0),
          _track('d1-unknown', disc: 1, number: -2),
          _track('d2-one', disc: 2, number: 1),
          _track('implicit-two', disc: 0, number: 2),
          _track('negative-three', disc: -1, number: 3),
          _track('d1-one', disc: 1, number: 1),
        ]);

        expect(collections.albums.single.tracks.map((track) => track.id), [
          'd1-one',
          'implicit-two',
          'negative-three',
          'd1-unknown',
          'd2-one',
          'd2-unknown',
        ]);
      },
    );

    test(
      'equal track numbers use normalized title and stable ID tie breakers',
      () {
        final collections = LibraryCollections.fromTracks([
          _track('b', title: '  Same Title '),
          _track('c', title: 'Zebra'),
          _track('a', title: 'same   title'),
          _track('d', title: 'Alpha'),
        ]);

        expect(collections.albums.single.tracks.map((track) => track.id), [
          'd',
          'a',
          'b',
          'c',
        ]);
      },
    );

    test(
      'artists play albums in album order and tracks in album track order',
      () {
        final collections = LibraryCollections.fromTracks([
          _track('z-one', album: 'Zebra', number: 1),
          _track('a-two', album: 'Alpha', number: 2),
          _track('a-one', album: 'Alpha', number: 1),
        ]);

        expect(collections.albums.map((album) => album.title), [
          'Alpha',
          'Zebra',
        ]);
        expect(collections.artists.single.albums.map((album) => album.title), [
          'Alpha',
          'Zebra',
        ]);
        expect(collections.artists.single.tracks.map((track) => track.id), [
          'a-one',
          'a-two',
          'z-one',
        ]);
      },
    );

    test(
      'only positive durations contribute and incomplete totals are marked',
      () {
        final collections = LibraryCollections.fromTracks([
          _track('known', duration: const Duration(microseconds: 1500001)),
          _track('also-known', duration: const Duration(microseconds: 2500002)),
          _track('missing', duration: null),
          _track('zero', duration: Duration.zero),
          _track('negative', duration: const Duration(seconds: -3)),
        ]);

        expect(
          collections.albums.single.totalDuration,
          const Duration(microseconds: 4000003),
        );
        expect(collections.albums.single.hasUnknownDuration, isTrue);
        expect(
          collections.artists.single.totalDuration,
          const Duration(microseconds: 4000003),
        );
        expect(collections.artists.single.hasUnknownDuration, isTrue);
        final complete = LibraryCollections.fromTracks([_track('known')]);
        expect(complete.albums.single.hasUnknownDuration, isFalse);
        expect(complete.artists.single.hasUnknownDuration, isFalse);
      },
    );

    test(
      'artwork candidate prefers cached cover, then remote, then first track',
      () {
        final plain = _track('plain', number: 1);
        final remote = _track(
          'remote',
          number: 2,
        ).copyWith(artwork: Uri.https('example.test', '/art.jpg'));
        final cached = _track(
          'cached',
          number: 3,
        ).copyWith(coverPath: '/missing/cover.jpg');
        final all = LibraryCollections.fromTracks([cached, plain, remote]);
        final noCache = LibraryCollections.fromTracks([plain, remote]);
        final noCover = LibraryCollections.fromTracks([plain]);

        expect(all.albums.single.artworkTrack, same(cached));
        expect(all.artists.single.artworkTrack, same(cached));
        expect(all.albums.single.coverPath, '/missing/cover.jpg');
        expect(noCache.albums.single.artworkTrack, same(remote));
        expect(noCache.albums.single.artwork, remote.artwork);
        expect(noCover.albums.single.artworkTrack, same(plain));
      },
    );

    test('the snapshot and all exposed collection lists are immutable', () {
      final input = [_track('one')];
      final collections = LibraryCollections.fromTracks(input);
      final album = collections.albums.single;
      final artist = collections.artists.single;
      input.add(_track('two'));

      expect(album.trackCount, 1);
      expect(artist.trackCount, 1);
      expect(() => collections.albums.clear(), throwsUnsupportedError);
      expect(() => collections.artists.clear(), throwsUnsupportedError);
      expect(() => album.tracks.clear(), throwsUnsupportedError);
      expect(() => artist.tracks.clear(), throwsUnsupportedError);
      expect(() => artist.albums.clear(), throwsUnsupportedError);
    });
  });
}

MusicTrack _track(
  String id, {
  String title = 'Song',
  String artist = 'Artist',
  String album = 'Album',
  String albumArtist = '',
  int disc = 0,
  int number = 0,
  Duration? duration = const Duration(minutes: 3),
  String filePath = '',
  String parentId = '',
  bool cloud = false,
}) => MusicTrack(
  id: id,
  sourceId: id,
  sourceType: cloud ? MusicSourceType.cloud115 : MusicSourceType.local,
  title: title,
  artist: artist,
  album: album,
  albumArtist: albumArtist,
  discNumber: disc,
  trackNumber: number,
  duration: duration,
  fileName: '$id.flac',
  filePath: filePath,
  parentId: parentId,
);

MusicTrack _unknown(
  String id, {
  String artist = 'Artist',
  String filePath = '',
  String parentId = '',
  bool cloud = false,
}) => _track(
  id,
  artist: artist,
  album: '',
  filePath: filePath,
  parentId: parentId,
  cloud: cloud,
);
