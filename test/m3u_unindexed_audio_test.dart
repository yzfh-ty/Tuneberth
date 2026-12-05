import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/features/library/data/m3u_playlist_service.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';

const _indexed = MusicTrack(
  id: 'local:indexed',
  sourceId: '/music',
  sourceType: MusicSourceType.local,
  title: 'Indexed',
  fileName: 'Indexed.mp3',
  filePath: '/music/Indexed.mp3',
);

const _cloud = MusicTrack(
  id: '115:42',
  sourceId: '42',
  sourceType: MusicSourceType.cloud115,
  title: 'Cloud',
);

void main() {
  final service = M3uPlaylistService(windows: false);

  test(
    'only unmatched supported local entries are proposed in playlist order',
    () {
      final document = service.parse('''
#EXTM3U
/music/Indexed.mp3
../audio/Zeta.FLAC
file:///music/Alpha.mp3
../audio/Second.opus
../audio/Zeta.FLAC
/music/notes.txt
''');
      expect(
        service.localFilesToImport(document, [
          _indexed,
        ], playlistPath: '/lists/night.m3u8'),
        ['/audio/Zeta.FLAC', '/music/Alpha.mp3', '/audio/Second.opus'],
      );
    },
  );

  test(
    'known comment identity wins over a moved or conflicting local location',
    () {
      final document = service.parse('''
#TUNEBERTH-ID:local%3Aindexed
/new/Copy.mp3
#TUNEBERTH-ID:115%3A42
/music/Cloud-cache.mp3
#TUNEBERTH-ID:local%3Amissing
/new/Unindexed.mp3
''');
      expect(service.localFilesToImport(document, [_indexed, _cloud]), [
        '/new/Unindexed.mp3',
      ]);
      expect(service.match(document, [_indexed, _cloud]).trackIds, [
        _indexed.id,
        _cloud.id,
      ]);
    },
  );

  test(
    'unmatched opaque sources are never guessed from titles or basenames',
    () {
      final document = service.parse('''
tuneberth://track/local%3Aindexed
tuneberth://track/local%3Amissing
content://provider/document/Unindexed.mp3
https://example.test/audio.mp3
http://example.test/audio.flac
ftp://example.test/audio.ogg
data:audio/mpeg;base64,example
fd://42
rtsp://example.test/audio.mp3
''');
      expect(service.localFilesToImport(document, [_indexed]), isEmpty);
      expect(service.match(document, [_indexed]).trackIds, [_indexed.id]);
    },
  );

  test(
    'file URIs preserve decoded Unicode, spaces, hash and percent filenames',
    () {
      final document = service.parse(
        'file:///Music/%E5%A4%9C%E6%9B%B2%20%231%20%25.flac',
      );
      expect(service.localFilesToImport(document, const []), [
        '/Music/夜曲 #1 %.flac',
      ]);
    },
  );

  test(
    'absolute paths work without an anchor and relative entries require one',
    () {
      final document = service.parse('/music/A.mp3\nrelative/B.flac');
      expect(service.localFilesToImport(document, const []), ['/music/A.mp3']);
      for (final invalidBase in [
        'night.m3u8',
        'https://example.test/night.m3u8',
        'content://provider/night.m3u8',
        'file:///lists/night.m3u8?token=private',
      ]) {
        expect(
          service.localFilesToImport(
            document,
            const [],
            playlistPath: invalidBase,
          ),
          ['/music/A.mp3'],
          reason: invalidBase,
        );
      }
    },
  );

  test('a local file URI anchor and normalized dot segments resolve deterministically', () {
    final document = service.parse('../music/../audio/A.mp3\n./B.FLAC');
    expect(
      service.localFilesToImport(
        document,
        const [],
        playlistPath: 'file:///lists/night.m3u8',
      ),
      ['/audio/A.mp3', '/lists/B.FLAC'],
    );
  });

  test('literal reserved characters in the selected playlist filename do not become entry URL parameters', () {
    expect(
      service.localFilesToImport(
        service.parse('Song.mp3'),
        const [],
        playlistPath: '/lists/#collections/night ?1.m3u8',
      ),
      ['/lists/#collections/Song.mp3'],
    );
  });

  test(
    'literal hash and POSIX question marks belong to raw audio filenames',
    () {
      expect(
        service.localFilesToImport(
          service.parse('/music/夜曲 #1.flac\n../music/夜曲 ?1.flac'),
          const [],
          playlistPath: '/lists/night.m3u8',
        ),
        ['/music/夜曲 #1.flac', '/music/夜曲 ?1.flac'],
      );
      final windows = M3uPlaylistService(windows: true);
      expect(
        windows.localFilesToImport(
          windows.parse(r'C:\Music\夜曲 #1.flac'),
          const [],
        ),
        [r'C:\Music\夜曲 #1.flac'],
      );
      expect(
        service.localFilesToImport(
          service.parse(
            'file:///music/%E5%A4%9C%E6%9B%B2%20%231.flac\nfile:///music/Song.flac?query=1',
          ),
          const [],
        ),
        ['/music/夜曲 #1.flac'],
      );
    },
  );

  test('queries, fragments, credentials, ports and remote file authorities are rejected', () {
    final values = [
      '/music/A.mp3?token=private',
      '/music/A.mp3#fragment',
      'relative/A.mp3?token=private',
      'relative/A.mp3#fragment',
      'file:///music/A.mp3?token=private',
      'file:///music/A.mp3#fragment',
      'file://user:credential@localhost/music/A.mp3',
      'file://localhost:1234/music/A.mp3',
      'file://remote/music/A.mp3',
      '//user:credential@remote/music/A.mp3',
      '//remote/music/A.mp3',
    ];
    expect(
      service.localFilesToImport(
        service.parse(values.join('\n')),
        const [],
        playlistPath: '/lists/night.m3u8',
      ),
      isEmpty,
    );
  });

  test('manually constructed entries and decoded file paths cannot smuggle NUL or controls', () {
    final document = M3uDocument(
      name: '',
      entries: [
        for (final value in [
          '/music/bad\u0000.mp3',
          '/music/bad\rname.mp3',
          '/music/bad\nname.mp3',
          'file:///music/bad%00.mp3',
          'file:///music/bad%0Aname.mp3',
        ])
          M3uEntry(location: value),
        const M3uEntry(location: '/music/Good.mp3'),
      ],
    );
    expect(service.localFilesToImport(document, const []), ['/music/Good.mp3']);
  });

  test('playlist formats, HLS segments and explicit directory paths are not audio candidates', () {
    final document = service.parse('''
/music/playlist.m3u
/music/playlist.m3u8
/music/segment.ts
/music/no-extension
/music/trailing.mp3.
/music/album.mp3/
file:///music/album.flac%2F
/music/album.mp3/notes.txt
/music/Song.aac
''');
    expect(service.localFilesToImport(document, const []), ['/music/Song.aac']);
    expect(
      () => service.parse('#EXTM3U\n#EXT-X-TARGETDURATION:10\nsegment.mp3'),
      throwsFormatException,
    );
  });

  test('POSIX case is preserved and only equivalent paths deduplicate', () {
    final document = service.parse('''
/music/Alpha.mp3
/music/alpha.mp3
/music/sub/../Alpha.mp3
file:///music/Alpha.mp3
''');
    expect(service.localFilesToImport(document, const []), [
      '/music/Alpha.mp3',
      '/music/alpha.mp3',
    ]);
  });

  test(
    'Windows drive, URI and relative aliases share case-insensitive identity',
    () {
      final windows = M3uPlaylistService(windows: true);
      final indexed = _indexed.copyWith(filePath: r'C:\Music\Indexed.mp3');
      final document = windows.parse(
        [
          r'c:\music\INDEXED.mp3',
          r'..\Music\New.FLAC',
          'file:///C:/Music/new.flac',
          r'C:\Music\Sub\..\NEW.FLAC',
          r'C:/Music/Second.mp3',
          r'c:\music\SECOND.MP3',
        ].join('\n'),
      );
      expect(
        windows.localFilesToImport(document, [
          indexed,
        ], playlistPath: r'C:\Lists\night.m3u8'),
        [r'C:\Music\New.FLAC', r'C:\Music\Second.mp3'],
      );
    },
  );

  test('Windows ambiguous drive-relative paths, UNC, device paths and alternate streams are rejected', () {
    final windows = M3uPlaylistService(windows: true);
    final document = windows.parse(
      [
        r'C:relative.mp3',
        r'\Music\root-relative.mp3',
        r'\\server\share\Network.mp3',
        'file://server/share/Network.mp3',
        r'\\?\C:\Music\Device.mp3',
        r'C:\Music\Song.mp3:Alternate.mp3',
        r'C:\Music\Song.mp3?token=private',
        r'C:\Music\Song.mp3#fragment',
        'C:\\Music\\directory.mp3\\',
      ].join('\n'),
    );
    expect(
      windows.localFilesToImport(
        document,
        const [],
        playlistPath: r'C:\Lists\night.m3u8',
      ),
      isEmpty,
    );
  });

  test(
    'existing offline copies are matched by local path and not proposed again',
    () {
      final offline = _indexed.copyWith(sourceType: MusicSourceType.offline);
      final document = service.parse('/music/Indexed.mp3\n/music/New.mp3');
      expect(service.localFilesToImport(document, [offline]), [
        '/music/New.mp3',
      ]);
      expect(service.match(document, [offline]).trackIds, [offline.id]);
    },
  );

  test(
    'proposing nonexistent files performs no filesystem lookup or parent scan',
    () {
      final result = IOOverrides.runZoned(
        () => service.localFilesToImport(
          service.parse('/nonexistent/music/Song.mp3\n../Audio.flac'),
          const [],
          playlistPath: '/nonexistent/lists/night.m3u8',
        ),
        createFile: (_) => throw StateError('must not open an audio file'),
        createDirectory: (_) => throw StateError('must not scan a parent'),
      );
      expect(result, [
        '/nonexistent/music/Song.mp3',
        '/nonexistent/Audio.flac',
      ]);
      expect(() => result.add('/another.mp3'), throwsUnsupportedError);
    },
  );

  test('matching and export remain unchanged after candidate discovery', () {
    final exported = service.export('Indexed', [_indexed, _cloud]);
    final document = service.parse('$exported/music/Unindexed.mp3\n');
    final before = service.match(document, [_indexed, _cloud]);
    expect(service.localFilesToImport(document, [_indexed, _cloud]), [
      '/music/Unindexed.mp3',
    ]);
    final after = service.match(document, [_indexed, _cloud]);
    expect(after.trackIds, before.trackIds);
    expect(after.unmatchedCount, before.unmatchedCount);
    expect(after.duplicateCount, before.duplicateCount);
    expect(service.export('Indexed', [_indexed, _cloud]), exported);
  });
}
