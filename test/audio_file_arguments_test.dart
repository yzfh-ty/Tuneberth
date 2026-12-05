import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/features/library/data/audio_file_arguments.dart';

void main() {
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
