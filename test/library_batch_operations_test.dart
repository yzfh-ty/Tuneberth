import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/app/app_dependencies.dart';
import 'package:tuneberth/core/storage/music_database.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/library/domain/track_search.dart';
import 'package:tuneberth/features/library/presentation/track_batch_bar.dart';

const _tracks = [
  MusicTrack(
    id: 'local:a',
    sourceId: '/music',
    sourceType: MusicSourceType.local,
    title: 'Ocean',
    artist: 'Wave',
    album: 'Night Drive',
    albumArtist: 'Various Artists',
  ),
  MusicTrack(
    id: 'local:b',
    sourceId: '/music',
    sourceType: MusicSourceType.local,
    title: 'Rain',
    artist: 'Sky',
    album: 'Morning',
    fileName: '02 Rain.flac',
  ),
  MusicTrack(
    id: 'local:c',
    sourceId: '/music',
    sourceType: MusicSourceType.local,
    title: 'Ocean',
    artist: 'Wave',
    album: 'Night Drive',
  ),
];

void main() {
  test(
    'collection projections reuse immutable results and refresh for real edits',
    () async {
      final deps = AppDependencies.createInMemory();
      addTearDown(deps.dispose);
      final library = deps.libraryController;
      library.seedTracksForTesting(_tracks);
      await library.setFavorites(['local:a', 'local:b'], true);
      final favorites = library.favoriteTracks;
      expect(identical(favorites, library.favoriteTracks), isTrue);
      expect(() => favorites.clear(), throwsUnsupportedError);
      final visible = library.tracks;
      expect(identical(visible, library.tracks), isTrue);
      expect(() => visible.clear(), throwsUnsupportedError);
      final id = (await library.createPlaylistWithTracks('投影', [
        'local:c',
        'local:a',
      ]))!;
      final playlistTracks = library.tracksForPlaylist(
        library.playlists.single,
      );
      expect(
        identical(
          playlistTracks,
          library.tracksForPlaylist(library.playlists.single),
        ),
        isTrue,
      );
      library.setSearchQuery('unrelated library query');
      expect(identical(favorites, library.favoriteTracks), isTrue);
      expect(
        identical(
          playlistTracks,
          library.tracksForPlaylist(library.playlists.single),
        ),
        isTrue,
      );
      await library.addTracksToPlaylist(id, ['local:b']);
      expect(
        library
            .tracksForPlaylist(library.playlists.single)
            .map((track) => track.id),
        ['local:c', 'local:a', 'local:b'],
      );
      await library.setFavorites(['local:b'], false);
      expect(library.favoriteTracks.single.id, 'local:a');
      library.seedTracksForTesting([
        _tracks[0].copyWith(title: 'Updated'),
        ..._tracks.skip(1),
      ]);
      expect(library.favoriteTracks.single.title, 'Updated');
      expect(
        library.tracksForPlaylist(library.playlists.single)[1].title,
        'Updated',
      );
    },
  );

  test(
    'query and selection caches invalidate when their actual input changes',
    () {
      final cache = TrackSearchCache();
      final matches = cache.filter(_tracks, 'ocean wave');
      expect(
        identical(matches, cache.filter(_tracks, '  OCEAN   WAVE ')),
        isTrue,
      );
      expect(cache.filter(_tracks, 'rain').single.id, 'local:b');
      final selection = TrackSelection()..selectAll(_tracks);
      final selected = selection.selected(_tracks);
      expect(identical(selected, selection.selected(_tracks)), isTrue);
      selection.toggle('local:a');
      expect(selection.selected(_tracks).map((track) => track.id), [
        'local:b',
        'local:c',
      ]);
      expect(() => selection.ids.clear(), throwsUnsupportedError);
      selection.clearIds();
      expect(selection.selected(_tracks), isEmpty);
    },
  );

  test('queue batch keeps identities/order and publishes one change', () async {
    final deps = AppDependencies.createInMemory();
    addTearDown(deps.dispose);
    await Future<void>.delayed(Duration.zero);
    var changes = 0;
    deps.playbackCoordinator.addListener(() => changes++);
    deps.playbackCoordinator.addTracksToQueue([
      _tracks[2],
      _tracks[0],
      _tracks[2],
      _tracks[1],
    ]);
    expect(deps.playbackCoordinator.queue.map((track) => track.id), [
      'local:c',
      'local:a',
      'local:b',
    ]);
    expect(deps.playbackCoordinator.currentTrack?.id, 'local:c');
    expect(deps.playbackCoordinator.isPlaying, isFalse);
    expect(changes, 1);
    deps.playbackCoordinator.addTracksToQueue(_tracks);
    expect(changes, 1);
  });

  test(
    'collection search matches unordered terms and preserves duplicates/order',
    () {
      expect(
        TrackSearch.filter(
          _tracks.reversed,
          '  WAVE  ocean ',
        ).map((track) => track.id),
        ['local:c', 'local:a'],
      );
      expect(TrackSearch.filter(_tracks, 'artists ocean').single.id, 'local:a');
      expect(TrackSearch.filter(_tracks, 'FLAC rain').single.id, 'local:b');
      expect(TrackSearch.filter(_tracks, 'ocean missing'), isEmpty);
      expect(TrackSearch.filter(_tracks, ' \n '), _tracks);
    },
  );

  test('selection prunes hidden identities and follows visible order', () {
    final selection = TrackSelection()..selectAll(_tracks);
    selection.reconcile(_tracks.take(2));
    expect(selection.ids, {'local:a', 'local:b'});
    expect(selection.selected(_tracks.reversed).map((track) => track.id), [
      'local:b',
      'local:a',
    ]);
    selection.toggle('local:b');
    expect(selection.ids, {'local:a'});
    selection.clear();
    expect(selection.active, isFalse);
    expect(selection.ids, isEmpty);
  });

  test(
    'database batch favorite FK failure rolls back the whole operation',
    () async {
      final db = await MusicDatabase.openInMemory();
      addTearDown(db.close);
      await db.upsertTracks(_tracks);
      await db.setFavorites(['local:b'], true);
      await expectLater(
        db.setFavorites(['local:a', 'missing'], true),
        throwsA(anything),
      );
      expect(await db.getFavoriteIds(), {'local:b'});
      await db.setFavorites(['local:a', 'local:a', 'local:c'], true);
      expect(await db.getFavoriteIds(), {'local:a', 'local:b', 'local:c'});
      await db.setFavorites(['local:a', 'local:c'], false);
      expect(await db.getFavoriteIds(), {'local:b'});
    },
  );

  test(
    'playlist bulk append is ordered/idempotent and rolls back unknown tracks',
    () async {
      final db = await MusicDatabase.openInMemory();
      addTearDown(db.close);
      await db.upsertTracks(_tracks);
      final id = await db.createPlaylistWithTracks('测试歌单', ['local:b']);
      await db.addTracksToPlaylist(id, [
        'local:c',
        'local:b',
        'local:a',
        'local:c',
      ]);
      expect((await db.getPlaylists()).single.trackIds, [
        'local:b',
        'local:c',
        'local:a',
      ]);
      await db.removeTracksFromPlaylist(id, ['local:c', 'local:c']);
      expect((await db.getPlaylists()).single.trackIds, ['local:b', 'local:a']);
      await expectLater(
        db.addTracksToPlaylist(id, ['local:c', 'missing']),
        throwsA(anything),
      );
      expect((await db.getPlaylists()).single.trackIds, ['local:b', 'local:a']);
      await expectLater(
        db.addTracksToPlaylist(9999, ['local:c']),
        throwsStateError,
      );
      await db.addTracksToPlaylist(id, ['local:c']);
      expect((await db.getPlaylists()).single.trackIds, [
        'local:b',
        'local:a',
        'local:c',
      ]);
    },
  );

  test('controller bulk writes survive reload and serialize rapid favorite toggles', () async {
    final db = await MusicDatabase.openInMemory();
    final deps = AppDependencies.createInMemory(database: db);
    addTearDown(deps.dispose);
    await db.upsertTracks(_tracks);
    await deps.libraryController.initialize();
    final library = deps.libraryController;
    await library.setFavorites(['local:a', 'local:b'], true);
    await Future.wait([
      library.toggleFavorite('local:a'),
      library.toggleFavorite('local:a'),
    ]);
    expect(library.favoriteIds, {'local:a', 'local:b'});
    final id = (await library.createPlaylist('顺序'))!;
    await Future.wait([
      library.addTracksToPlaylist(id, ['local:c', 'local:a']),
      library.addTracksToPlaylist(id, ['local:a', 'local:b']),
    ]);
    expect(library.playlists.single.trackIds, [
      'local:c',
      'local:a',
      'local:b',
    ]);
    await library.removeTracksFromPlaylist(id, ['local:c', 'local:b']);
    await library.initialize();
    expect(library.favoriteIds, {'local:a', 'local:b'});
    expect(library.playlists.single.trackIds, ['local:a']);
  });

  test(
    'controller failed database edit is not published and next edit can run',
    () async {
      final db = await MusicDatabase.openInMemory();
      final deps = AppDependencies.createInMemory(database: db);
      addTearDown(deps.dispose);
      await db.upsertTracks(_tracks);
      await deps.libraryController.initialize();
      await db.syncTracksForSource(MusicSourceType.local, [_tracks.first]);
      // Simulate a scan deleting DB rows while an old page still holds identities.
      await expectLater(
        deps.libraryController.setFavorites(['local:a', 'local:b'], true),
        throwsA(anything),
      );
      expect(deps.libraryController.favoriteIds, isEmpty);
      expect(await db.getFavoriteIds(), isEmpty);
      await deps.libraryController.setFavorites(['local:a'], true);
      expect(deps.libraryController.favoriteIds, {'local:a'});
      await expectLater(
        deps.libraryController.setFavorites(['unknown'], true),
        throwsArgumentError,
      );
      expect(deps.libraryController.favoriteIds, {'local:a'});
    },
  );
}
