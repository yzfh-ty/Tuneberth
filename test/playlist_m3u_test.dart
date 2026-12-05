import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:tuneberth/core/auth/auth_session.dart';
import 'package:tuneberth/core/auth/token_store.dart';
import 'package:tuneberth/core/network/open115_client.dart';
import 'package:tuneberth/core/storage/music_database.dart';
import 'package:tuneberth/features/library/data/m3u_playlist_service.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/library/presentation/library_controller.dart';

const _a = MusicTrack(
  id: 'local:a',
  sourceId: '/music',
  sourceType: MusicSourceType.local,
  title: 'Alpha',
  filePath: '/music/Alpha.mp3',
);
const _b = MusicTrack(
  id: 'local:b',
  sourceId: '/music',
  sourceType: MusicSourceType.local,
  title: 'Beta',
  filePath: '/music/Beta.mp3',
);
const _cloud = MusicTrack(
  id: '115:42',
  sourceId: '42',
  sourceType: MusicSourceType.cloud115,
  title: 'Cloud',
  duration: Duration(seconds: 120),
);
const _tracks = [_a, _b, _cloud];

void main() {
  group('M3U', () {
    final service = M3uPlaylistService(windows: false);

    test(
      'UTF-8 BOM, CRLF, comments and relative paths preserve source order',
      () {
        final document = service.parse(
          '\ufeff#EXTM3U\r\n#PLAYLIST:夜间精选\r\n#EXTINF:120,Beta\r\n../music/Beta.mp3\r\n# ignored\r\n../music/Alpha.mp3\r\n',
        );
        final matches = service.match(
          document,
          _tracks,
          playlistPath: '/lists/night.m3u8',
        );
        expect(document.name, '夜间精选');
        expect(matches.trackIds, [_b.id, _a.id]);
        expect(matches.unmatchedCount, 0);
      },
    );

    test('file URIs preserve Chinese names, spaces and special characters', () {
      final track = _a.copyWith(filePath: '/music/夜曲 #1 %.flac');
      final text = service.export('中文歌单', [track]);
      final withoutIdentity = text
          .split('\n')
          .where((line) => !line.startsWith('#TUNEBERTH-ID:'))
          .join('\n');
      expect(service.match(service.parse(withoutIdentity), [track]).trackIds, [
        track.id,
      ]);
    });

    test('Windows drive paths and file URIs follow Windows case rules', () {
      final windows = M3uPlaylistService(windows: true);
      final track = _a.copyWith(filePath: r'C:\Music\Alpha.mp3');
      final document = windows.parse(
        'c:\\music\\ALPHA.mp3\nfile:///C:/Music/Alpha.mp3',
      );
      final matches = windows.match(document, [track]);
      expect(matches.trackIds, [track.id]);
      expect(matches.duplicateCount, 1);
    });

    test(
      'SAF export preserves identity instead of fabricating a file path',
      () {
        final track = _a.copyWith(
          id: 'local:document:AbC',
          filePath: 'content://documents/tree/primary%3AMusic/document/AbC',
        );
        for (final windows in [false, true]) {
          final exporter = M3uPlaylistService(windows: windows);
          final text = exporter.export('Documents', [track]);
          expect(text, isNot(contains('file:')));
          expect(text, isNot(contains('content:')));
          final withoutIdentity = text
              .split('\n')
              .where((line) => !line.startsWith('#TUNEBERTH-ID:'))
              .join('\n');
          expect(
            exporter.match(exporter.parse(withoutIdentity), [track]).trackIds,
            [track.id],
          );
        }
      },
    );

    test(
      'cloud export round-trips stable IDs and never exports playback URLs',
      () {
        final text = service.export('Mixed\n#injection', [_b, _cloud, _a]);
        final document = service.parse(text);
        expect(document.name, 'Mixed #injection');
        expect(service.match(document, _tracks).trackIds, [
          _b.id,
          _cloud.id,
          _a.id,
        ]);
        expect(text, contains('tuneberth://track/'));
        expect(text, isNot(contains('https://')));
        expect(text, isNot(contains('access_token')));
        // The URI itself can restore cloud identity without custom comments.
        expect(
          service
              .match(service.parse('tuneberth://track/115%3A42'), _tracks)
              .trackIds,
          [_cloud.id],
        );
      },
    );

    test(
      'unmatched sources and duplicates are counted without filename guesses',
      () {
        final document = service.parse(
          '/music/Alpha.mp3\n/music/Alpha.mp3\n/elsewhere/Alpha.mp3\nhttps://example.com/music.mp3',
        );
        final matches = service.match(document, _tracks);
        expect(matches.trackIds, [_a.id]);
        expect(matches.duplicateCount, 1);
        expect(matches.unmatchedCount, 2);
      },
    );

    test('HLS and oversized files fail with a useful format error', () {
      expect(
        () => service.parse('#EXTM3U\n#EXT-X-TARGETDURATION:10\na.ts'),
        throwsFormatException,
      );
      expect(
        () => service.parse('x' * (M3uPlaylistService.maxBytes + 1)),
        throwsFormatException,
      );
      expect(
        () => service.parseBytes([0xff, 0xfe, 0xff]),
        throwsFormatException,
      );
    });
  });

  group('playlist storage', () {
    late MusicDatabase database;
    late Directory directory;
    late String path;

    setUp(() async {
      directory = await Directory.systemTemp.createTemp('tuneberth_playlists_');
      path = p.join(directory.path, 'library.db');
      database = await MusicDatabase.open(customPath: path);
      await database.upsertTracks(_tracks);
    });
    tearDown(() async {
      await database.close();
      await directory.delete(recursive: true);
    });

    test('bulk creation deduplicates entries and reordered positions survive restart', () async {
      final id = await database.createPlaylistWithTracks('Imported', [
        _b.id,
        _a.id,
        _b.id,
        _cloud.id,
      ]);
      expect((await database.getPlaylists()).single.trackIds, [
        _b.id,
        _a.id,
        _cloud.id,
      ]);
      await database.setPlaylistTrackOrder(id, [_cloud.id, _b.id, _a.id]);
      await database.close();
      database = await MusicDatabase.open(customPath: path);
      expect((await database.getPlaylists()).single.trackIds, [
        _cloud.id,
        _b.id,
        _a.id,
      ]);
    });

    test(
      'invalid ordering is rejected without deleting or duplicating items',
      () async {
        final id = await database.createPlaylistWithTracks('Ordered', [
          _a.id,
          _b.id,
        ]);
        await expectLater(
          database.setPlaylistTrackOrder(id, [_a.id, _a.id]),
          throwsArgumentError,
        );
        await expectLater(
          database.setPlaylistTrackOrder(id, [_a.id]),
          throwsArgumentError,
        );
        expect((await database.getPlaylists()).single.trackIds, [_a.id, _b.id]);
      },
    );

    test(
      'an import referencing a missing track rolls back the whole playlist',
      () async {
        await expectLater(
          database.createPlaylistWithTracks('Invalid', [
            _a.id,
            'local:missing',
          ]),
          throwsA(isA<DatabaseException>()),
        );
        expect(await database.getPlaylists(), isEmpty);
      },
    );

    test('concurrent playback increments are atomic and progress saves do not increment', () async {
      await Future.wait(
        List.generate(
          50,
          (index) => database.recordPlayback(
            _a.id,
            positionMs: index,
            incrementPlayCount: true,
          ),
        ),
      );
      expect((await database.getRecentHistory()).single.playCount, 50);
      await database.recordPlayback(_a.id, positionMs: 42000);
      expect((await database.getRecentHistory()).single.playCount, 50);
      expect(await database.getLastPositionMs(_a.id), 42000);
    });
  });

  test(
    'controller move uses the final index and keeps every playlist member',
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
      controller.seedTracksForTesting(_tracks);
      final id = (await controller.createPlaylistWithTracks(
        'Move',
        _tracks.map((track) => track.id).toList(),
      ))!;

      await controller.movePlaylistTrack(id, 0, 2);
      expect(controller.playlists.single.trackIds, [_b.id, _cloud.id, _a.id]);
      await controller.movePlaylistTrack(id, 2, 0);
      expect(controller.playlists.single.trackIds, [_a.id, _b.id, _cloud.id]);
      await expectLater(
        controller.setPlaylistTrackOrder(id, [_a.id]),
        throwsArgumentError,
      );
    },
  );
}
