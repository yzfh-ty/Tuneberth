import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/features/library/data/audio_file_arguments.dart';

void main() {
  test(
    'drops reject relative text and non-file URLs before cwd resolution',
    () {
      expect(
        AudioFileArguments.parseDrop([
          'song.mp3',
          'file:relative.mp3',
          '--',
          '-song.flac',
          'https://example.test/song.mp3',
          'content://provider/song',
          'file://remote/music/song.mp3',
          'file:///music/song.mp3?secret=1',
          '/music/歌 #?.mp3',
          'file:///music/percent%2520name.flac',
          '/music/歌 #?.mp3',
          'bad\u0000.mp3',
        ], windows: false),
        ['/music/歌 #?.mp3', '/music/percent%20name.flac'],
      );
    },
  );

  test(
    'Windows drops preserve UNC and deduplicate normalized file identities',
    () {
      expect(
        AudioFileArguments.parseDrop([
          r'C:\音乐\a b.flac',
          'file:///C:/%E9%9F%B3%E4%B9%90/a%20b.flac',
          r'\\server\music\song.mp3',
          r'C:relative.mp3',
          r'\relative.mp3',
          'file:///relative.mp3',
        ], windows: true),
        [r'C:\音乐\a b.flac', r'\\server\music\song.mp3'],
      );
    },
  );

  test('Windows drops reject incomplete paths before resolving a drive', () {
    expect(
      AudioFileArguments.parseDrop([
        r'C:relative.mp3',
        r'\relative.mp3',
        '/relative.mp3',
        'file:relative.mp3',
        'file:/relative.mp3',
        'file:///relative.mp3',
        'file:///C:relative.mp3',
        'file:///C%3Arelative.mp3',
        'file://server',
      ], windows: true),
      isEmpty,
    );
  });

  test('Windows drops decode drive and UNC file URIs only once', () {
    expect(
      AudioFileArguments.parseDrop([
        'file:///C:/Music/a%20%23%25.flac',
        r'c:\music\a #%.flac',
        'file://server/share/%E6%AD%8C%20%2520.mp3',
        r'\\SERVER\share\歌 %20.mp3',
        'D:/Music/other.flac',
        'file:///C:/Music/query.mp3?token=secret',
        'file:///C:/Music/fragment.mp3#part',
        'file://user@server/share/song.mp3',
        'file://server:123/share/song.mp3',
        'file:///C:/Music/bad%00.mp3',
      ], windows: true),
      [
        r'C:\Music\a #%.flac',
        r'\\server\share\歌 %20.mp3',
        r'D:\Music\other.flac',
      ],
    );
  });

  test('drop budgets apply even to duplicates or invalid paths', () {
    expect(
      () => AudioFileArguments.parseDrop(List.filled(257, '/music/a.mp3')),
      throwsFormatException,
    );
    expect(
      () => AudioFileArguments.parseDrop(['a' * 16385]),
      throwsFormatException,
    );
    expect(
      () => AudioFileArguments.parseDrop(List.filled(20, '/${'歌' * 5000}.mp3')),
      throwsFormatException,
    );
    expect(
      AudioFileArguments.parseDrop(
        List.filled(256, '/music/a.mp3'),
        windows: false,
      ),
      ['/music/a.mp3'],
    );
  });

  test('Windows arguments preserve spaces, Unicode and explicit order', () {
    expect(
      AudioFileArguments.parse(
        [r'音乐\第一首.flac', r'C:\Music\a b.mp3', r'c:\music\A B.mp3'],
        windows: true,
        workingDirectory: r'C:\听泊',
      ),
      [r'C:\听泊\音乐\第一首.flac', r'C:\Music\a b.mp3'],
    );
  });

  test('decodes file URIs and never turns remote URLs into local paths', () {
    expect(
      AudioFileArguments.parse(
        [
          'file:///C:/Music/a%20b.flac',
          'https://example.invalid/private.mp3?token=hidden',
          'content://provider/123',
          'file:///C:/Music/a.flac?query=1',
          'file:///C:/Music/a.flac#fragment',
          '',
          'bad\u0000.flac',
        ],
        windows: true,
        workingDirectory: r'C:\Music',
      ),
      [r'C:\Music\a b.flac'],
    );
  });

  test('POSIX identities are case sensitive and -- permits a leading dash', () {
    expect(
      AudioFileArguments.parse(
        ['--ignored', 'A.flac', 'a.flac', '--', '-single.flac'],
        windows: false,
        workingDirectory: '/music',
      ),
      ['/music/A.flac', '/music/a.flac', '/music/-single.flac'],
    );
  });

  test(
    'POSIX file URIs reject a remote authority and decode literal names',
    () {
      expect(
        AudioFileArguments.parse(
          ['file://remote/music/a.mp3', 'file:///music/%E6%AD%8C%23%3F.mp3'],
          windows: false,
          workingDirectory: '/tmp',
        ),
        ['/music/歌#?.mp3'],
      );
    },
  );
}
