import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:tuneberth/core/storage/music_database.dart';
import 'package:tuneberth/features/library/data/local_library_scanner.dart';
import 'package:tuneberth/features/library/data/local_metadata_reader.dart';
import 'package:tuneberth/features/library/domain/library_merge.dart';
import 'package:tuneberth/features/library/domain/lyrics_parser.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';

void main() {
  test(
    'MusicDatabase persists tracks, favorites, playlists, and history',
    () async {
      final db = await MusicDatabase.openInMemory();
      addTearDown(db.close);

      const t1 = MusicTrack(
        id: '115:101',
        sourceId: '101',
        sourceType: MusicSourceType.cloud115,
        title: 'Night Drive',
        artist: 'Synth',
        album: 'Neon',
        duration: Duration(seconds: 210),
        extension: 'flac',
        pickCode: 'pc101',
        sha1: 'sha1-101',
      );
      const t2 = MusicTrack(
        id: 'local:202',
        sourceId: '/music',
        sourceType: MusicSourceType.local,
        title: 'Morning Rain',
        artist: 'Acoustic',
        duration: Duration(seconds: 185),
        extension: 'mp3',
        filePath: '/music/morning.mp3',
      );

      await db.upsertTracks([t1, t2]);
      final loaded = await db.getAllTracks();
      expect(loaded.length, 2);

      await db.setFavorite(t1.id, true);
      expect(await db.getFavoriteIds(), {t1.id});

      final pid = await db.createPlaylist('深夜歌单');
      await db.addTrackToPlaylist(pid, t1.id);
      await db.addTrackToPlaylist(pid, t2.id);
      var playlists = await db.getPlaylists();
      expect(playlists.single.name, '深夜歌单');
      expect(playlists.single.trackIds, [t1.id, t2.id]);

      // Syncing cloud tracks keeps existing track IDs' favorites and playlist links intact.
      await db.syncTracksForSource(MusicSourceType.cloud115, [
        t1.copyWith(album: 'Neon Deluxe'),
      ]);
      expect(await db.getFavoriteIds(), {t1.id});
      expect((await db.getTrackById(t1.id))?.album, 'Neon Deluxe');

      await db.recordPlayback(
        t1.id,
        positionMs: 42000,
        incrementPlayCount: true,
      );
      expect(await db.getLastPositionMs(t1.id), 42000);
      final history = await db.getRecentHistory();
      expect(history.single.playCount, 1);

      await db.renamePlaylist(pid, '驾驶歌单');
      await db.removeTrackFromPlaylist(pid, t2.id);
      playlists = await db.getPlaylists();
      expect(playlists.single.name, '驾驶歌单');
      expect(playlists.single.trackIds, [t1.id]);

      await db.deletePlaylist(pid);
      expect(await db.getPlaylists(), isEmpty);
    },
  );

  test(
    'LibraryMerge prefers local on SHA1 match and lossless on fuzzy match',
    () {
      const cloudSameSha = MusicTrack(
        id: '115:1',
        sourceId: '1',
        sourceType: MusicSourceType.cloud115,
        title: 'Ocean',
        artist: 'Wave',
        extension: 'flac',
        sha1: 'ABCDEF',
        duration: Duration(seconds: 200),
      );
      const localSameSha = MusicTrack(
        id: 'local:1',
        sourceId: '/m',
        sourceType: MusicSourceType.local,
        title: 'Ocean',
        artist: 'Wave',
        extension: 'flac',
        sha1: 'abcdef',
        duration: Duration(seconds: 200),
      );
      const localMp3 = MusicTrack(
        id: 'local:2',
        sourceId: '/m',
        sourceType: MusicSourceType.local,
        title: 'Starlight',
        artist: 'Sky',
        extension: 'mp3',
        bitrate: 320000,
        duration: Duration(seconds: 180),
      );
      const cloudFlac = MusicTrack(
        id: '115:2',
        sourceId: '2',
        sourceType: MusicSourceType.cloud115,
        title: '02. Starlight',
        artist: 'Sky',
        extension: 'flac',
        bitrate: 900000,
        duration: Duration(seconds: 181),
      );

      final merged = LibraryMerge.merge([
        cloudSameSha,
        localSameSha,
        localMp3,
        cloudFlac,
      ]);

      expect(merged.tracks.length, 2);
      expect(merged.stats.duplicateCount, 2);
      expect(merged.stats.localPreferredCount, 1);
      expect(merged.tracks.map((t) => t.id), containsAll(['local:1', '115:2']));

      final searched = LibraryMerge.merge([
        cloudSameSha,
        localSameSha,
        localMp3,
        cloudFlac,
      ], keyword: 'star');
      expect(searched.tracks.single.id, '115:2');
    },
  );

  test(
    'track ID migration snapshots chained IDs and preserves all links',
    () async {
      final db = await MusicDatabase.openInMemory();
      addTearDown(db.close);
      const first = MusicTrack(
        id: 'local:legacy-first',
        sourceId: '/music',
        sourceType: MusicSourceType.local,
        title: 'First',
        filePath: '/music/First.flac',
      );
      final second = first.copyWith(
        id: 'local:legacy-second',
        title: 'Second',
        filePath: '/music/Second.flac',
      );
      await db.upsertTracks([first, second]);
      final playlistId = await db.createPlaylist('Keep order');
      await db.setFavorite(first.id, true);
      for (final track in [first, second]) {
        await db.addTrackToPlaylist(playlistId, track.id);
        await db.recordPlayback(
          track.id,
          positionMs: track == first ? 1000 : 2000,
          incrementPlayCount: true,
        );
      }
      final nextFirst = first.copyWith(id: second.id);
      final nextSecond = second.copyWith(id: 'local:new-second');

      await db.syncTracksForSource(
        MusicSourceType.local,
        [nextFirst, nextSecond],
        trackIdMigrations: {first.id: nextFirst.id, second.id: nextSecond.id},
      );

      expect(await db.getTrackById(first.id), isNull);
      expect((await db.getTrackById(nextFirst.id))?.title, 'First');
      expect((await db.getTrackById(nextSecond.id))?.title, 'Second');
      expect(await db.getFavoriteIds(), {nextFirst.id});
      expect((await db.getPlaylists()).single.trackIds, [
        nextFirst.id,
        nextSecond.id,
      ]);
      expect(await db.getLastPositionMs(nextFirst.id), 1000);
      expect(await db.getLastPositionMs(nextSecond.id), 2000);
      expect((await db.getRecentHistory()).map((entry) => entry.playCount), [
        1,
        1,
      ]);
    },
  );

  test('invalid ID migrations leave the existing source untouched', () async {
    final db = await MusicDatabase.openInMemory();
    addTearDown(db.close);
    const existing = MusicTrack(
      id: 'local:keep',
      sourceId: '/music',
      sourceType: MusicSourceType.local,
      title: 'Keep',
    );
    await db.upsertTracks([existing]);
    await db.setFavorite(existing.id, true);
    final replacement = existing.copyWith(id: 'local:replacement');

    await expectLater(
      db.syncTracksForSource(
        MusicSourceType.local,
        [replacement],
        trackIdMigrations: {'local:missing': replacement.id},
      ),
      throwsArgumentError,
    );

    expect((await db.getAllTracks()).single.id, existing.id);
    expect(await db.getFavoriteIds(), {existing.id});
  });

  test(
    'LyricsParser parses LRC timestamps, multi-tags, offset, and plain text',
    () {
      const lrc = '''
[ti:Sample]
[offset:500]
[00:01.00][00:10.00]Chorus line
[00:05.50]Verse line
''';
      final parsed = LyricsParser.parse(lrc);
      expect(parsed.isSynced, isTrue);
      expect(parsed.lines.length, 3);
      expect(parsed.lines[0].timestamp, const Duration(milliseconds: 1500));
      expect(parsed.lines[1].timestamp, const Duration(milliseconds: 6000));
      expect(parsed.lines[2].timestamp, const Duration(milliseconds: 10500));

      expect(parsed.activeLineIndexAt(const Duration(milliseconds: 1000)), -1);
      expect(parsed.activeLineIndexAt(const Duration(milliseconds: 2000)), 0);
      expect(parsed.activeLineIndexAt(const Duration(milliseconds: 7000)), 1);
      expect(parsed.activeLineIndexAt(const Duration(milliseconds: 12000)), 2);

      final plain = LyricsParser.parse('Line one\nLine two');
      expect(plain.isSynced, isFalse);
      expect(plain.lines.map((l) => l.text), ['Line one', 'Line two']);
    },
  );

  test(
    'LocalLibraryScanner discovers audio files and companion .lrc lyrics',
    () async {
      final tempDir = await Directory.systemTemp.createTemp('tuneberth_scan_');
      addTearDown(() => tempDir.delete(recursive: true));

      final audioFile = File(p.join(tempDir.path, '01. Artist X - Hello.flac'));
      await audioFile.writeAsBytes([0, 1, 2, 3]);
      final lrcFile = File(p.join(tempDir.path, '01. Artist X - Hello.lrc'));
      await lrcFile.writeAsString('[00:02.00]Hello world');
      final ignoredFile = File(p.join(tempDir.path, 'notes.txt'));
      await ignoredFile.writeAsString('ignore me');

      final scanner = LocalLibraryScanner(
        metadataReader: LocalMetadataReader(),
      );
      final tracks = await scanner.scanFolders([tempDir.path]);

      expect(tracks.length, 1);
      expect(tracks.single.title, 'Hello');
      expect(tracks.single.artist, 'Artist X');
      expect(tracks.single.lyrics, contains('Hello world'));
    },
  );
}
