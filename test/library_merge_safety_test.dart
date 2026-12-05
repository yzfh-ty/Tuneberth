import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/features/library/domain/library_merge.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';

void main() {
  test('fuzzy merge preserves tracks with missing or unknown artists', () {
    for (final artist in ['', ' ', 'Unknown Artist', '未知艺术家']) {
      final tracks = [
        _track('first', artist: artist),
        _track('second', artist: artist, extension: 'flac'),
      ];

      final result = LibraryMerge.merge(tracks);

      expect(
        result.tracks.map((track) => track.id),
        containsAll(['first', 'second']),
      );
      expect(result.stats.duplicateCount, 0, reason: 'artist: $artist');
    }
  });

  test('fuzzy merge requires a known positive duration on both tracks', () {
    for (final duration in [null, Duration.zero, const Duration(seconds: -1)]) {
      final incomplete = _track('incomplete', duration: duration);
      final known = _track('known', extension: 'flac');

      final result = LibraryMerge.merge([incomplete, known]);

      expect(result.tracks.length, 2, reason: 'duration: $duration');
      expect(result.stats.duplicateCount, 0);
    }

    expect(
      LibraryMerge.merge([
        _track('first', duration: null),
        _track('second', duration: null),
      ]).tracks.length,
      2,
    );
  });

  test('fuzzy merge preserves conflicting album versions', () {
    final result = LibraryMerge.merge([
      _track('studio', album: 'Night Drive'),
      _track('deluxe', album: 'Night Drive (Deluxe)', extension: 'flac'),
      _track('live', album: 'Live at Home', extension: 'flac'),
    ]);

    expect(result.tracks.length, 3);
    expect(result.stats.duplicateCount, 0);
  });

  test('unknown album cannot bridge conflicting known album versions', () {
    for (final unknownAlbum in ['', 'Unknown Album', '未知专辑']) {
      final result = LibraryMerge.merge([
        _track('unknown', album: unknownAlbum),
        _track('studio', album: 'Night Drive'),
        _track('live', album: 'Live at Home', extension: 'flac'),
      ]);

      expect(result.tracks.length, 2, reason: 'album: $unknownAlbum');
      expect(result.tracks.map((track) => track.id), contains('live'));
      expect(result.stats.duplicateCount, 1);
    }
  });

  test('fuzzy duration tolerance applies to every member without chaining', () {
    for (final durations in [
      [180, 183, 186],
      [183, 180, 186],
      [186, 183, 180],
    ]) {
      final result = LibraryMerge.merge([
        for (var index = 0; index < durations.length; index++)
          _track('track-$index', duration: Duration(seconds: durations[index])),
      ]);

      expect(result.tracks.length, 2, reason: 'durations: $durations');
      expect(result.stats.duplicateCount, 1);
    }
  });

  test('fuzzy matches retain quality preference with normalized metadata', () {
    final result = LibraryMerge.merge([
      _track('local-mp3', album: ' Night   Drive '),
      _track(
        'cloud-flac',
        sourceType: MusicSourceType.cloud115,
        title: '02. STARLIGHT',
        artist: ' Sky ',
        album: 'night drive',
        duration: const Duration(seconds: 183),
        extension: 'flac',
      ),
    ]);

    expect(result.tracks.single.id, 'cloud-flac');
    expect(result.stats.duplicateCount, 1);
    expect(result.stats.qualityPreferredCount, 1);
  });

  test('exact SHA match still prefers local despite incomplete metadata', () {
    final result = LibraryMerge.merge([
      _track(
        'cloud',
        sourceType: MusicSourceType.cloud115,
        artist: '',
        album: 'Cloud tags',
        duration: null,
        extension: 'flac',
        sha1: ' ABCDEF ',
      ),
      _track(
        'local',
        title: 'Different tags',
        artist: 'Unknown Artist',
        album: 'Local tags',
        duration: Duration.zero,
        sha1: 'abcdef',
      ),
    ]);

    expect(result.tracks.single.id, 'local');
    expect(result.stats.duplicateCount, 1);
    expect(result.stats.localPreferredCount, 1);
    expect(result.stats.qualityPreferredCount, 0);
  });

  test(
    'restored identities never deduplicate against playable or other imports',
    () {
      final playable = _track('local:live', sha1: 'abcdef');
      const origin = RestoredTrackOrigin(
        libraryId: '0123456789abcdef0123456789abcdef',
        trackId: 'local:live',
        sourceType: MusicSourceType.local,
      );
      final imported = playable.copyWith(
        id: 'restore:first',
        sourceType: MusicSourceType.unresolved,
        restoredFrom: origin,
      );
      final other = imported.copyWith(id: 'restore:second');
      final result = LibraryMerge.merge([playable, imported, other]);
      expect(result.tracks.map((track) => track.id).toSet(), {
        playable.id,
        imported.id,
        other.id,
      });
      expect(result.stats.duplicateCount, 0);
      expect(
        LibraryMerge.merge(
          [playable, imported, other],
          sourceFilter: LibrarySourceFilter.local,
        ).tracks.map((track) => track.id),
        [playable.id],
      );
      expect(
        LibraryMerge.merge(
          [playable, imported, other],
          sourceFilter: LibrarySourceFilter.unresolved,
        ).tracks.map((track) => track.id).toSet(),
        {imported.id, other.id},
      );
      expect(
        LibraryMerge.merge([
          playable,
          imported,
          other,
        ], sourceFilter: LibrarySourceFilter.cloud115).tracks,
        isEmpty,
      );
    },
  );
}

MusicTrack _track(
  String id, {
  MusicSourceType sourceType = MusicSourceType.local,
  String title = 'Starlight',
  String artist = 'Sky',
  String album = '',
  Duration? duration = const Duration(seconds: 180),
  String extension = 'mp3',
  String sha1 = '',
}) {
  return MusicTrack(
    id: id,
    sourceId: 'source',
    sourceType: sourceType,
    title: title,
    artist: artist,
    album: album,
    duration: duration,
    extension: extension,
    sha1: sha1,
  );
}
