import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/core/auth/auth_session.dart';
import 'package:tuneberth/core/auth/token_store.dart';
import 'package:tuneberth/core/network/open115_client.dart';
import 'package:tuneberth/features/library/domain/library_merge.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/library/presentation/library_controller.dart';

const _cloud = MusicTrack(
  id: '115:ocean',
  sourceId: 'ocean',
  sourceType: MusicSourceType.cloud115,
  title: 'Ocean',
  artist: 'Wave',
  extension: 'mp3',
  duration: Duration(seconds: 200),
  sha1: 'SAME-CONTENT',
);
const _local = MusicTrack(
  id: 'local:ocean',
  sourceId: '/music',
  sourceType: MusicSourceType.local,
  title: 'Ocean',
  artist: 'Wave',
  extension: 'mp3',
  duration: Duration(seconds: 200),
  sha1: 'same-content',
);

void main() {
  late LibraryController controller;

  setUp(() {
    final client = Open115Client();
    final auth = AuthSession(tokenStore: InMemoryTokenStore(), client: client);
    controller = LibraryController(authSession: auth);
    addTearDown(client.dispose);
    addTearDown(auth.dispose);
    addTearDown(controller.dispose);
  });

  test(
    'adding a local duplicate keeps the already favorited cloud track',
    () async {
      controller.seedTracksForTesting([_cloud]);
      await controller.toggleFavorite(_cloud.id);
      controller.seedTracksForTesting([_cloud, _local]);

      expect(controller.tracks.single.id, _local.id);
      expect(controller.favoriteTracks.single.id, _cloud.id);
      expect(controller.favoriteIds, {_cloud.id});
    },
  );

  test(
    'an unfavorited higher quality copy never replaces a favorite',
    () async {
      final cloud = _cloud.copyWith(sha1: 'cloud-mp3');
      final local = _local.copyWith(sha1: 'local-flac', extension: 'flac');
      controller.seedTracksForTesting([cloud]);
      await controller.toggleFavorite(cloud.id);
      controller.seedTracksForTesting([cloud, local]);

      expect(controller.tracks.single.id, local.id);
      expect(controller.favoriteTracks.single.id, cloud.id);
    },
  );

  test(
    'library search, source and sort controls do not filter favorites',
    () async {
      final dawn = _cloud.copyWith(id: '115:dawn', title: 'Dawn', sha1: 'DAWN');
      controller.seedTracksForTesting([_cloud, _local, dawn]);
      await controller.toggleFavorite(_cloud.id);
      await controller.toggleFavorite(dawn.id);

      for (final source in LibrarySourceFilter.values) {
        controller.setSourceFilter(source);
        controller.setSearchQuery('no matching track');
        controller.setSortOrder(LibrarySortOrder.recent);

        expect(controller.tracks, isEmpty);
        expect(controller.favoriteTracks.map((track) => track.id), [
          dawn.id,
          _cloud.id,
        ]);
      }
    },
  );

  test('only favorites compete in deduplication and un-favoriting reveals the other', () async {
    controller.seedTracksForTesting([_cloud, _local]);
    await controller.toggleFavorite(_cloud.id);
    expect(controller.favoriteTracks.single.id, _cloud.id);

    await controller.toggleFavorite(_local.id);
    expect(controller.favoriteTracks.single.id, _local.id);
    expect(controller.favoriteIds, {_cloud.id, _local.id});

    await controller.toggleFavorite(_local.id);
    expect(controller.favoriteTracks.single.id, _cloud.id);
    expect(controller.isFavorite(_local.id), isFalse);

    await controller.toggleFavorite(_cloud.id);
    expect(controller.favoriteTracks, isEmpty);
    expect(controller.favoriteIds, isEmpty);
  });
}
