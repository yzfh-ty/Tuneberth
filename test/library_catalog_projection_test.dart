import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:tuneberth/core/auth/auth_session.dart';
import 'package:tuneberth/core/auth/token_store.dart';
import 'package:tuneberth/core/network/open115_client.dart';
import 'package:tuneberth/core/network/open115_gateway.dart';
import 'package:tuneberth/core/storage/music_database.dart';
import 'package:tuneberth/features/library/data/local_library_scanner.dart';
import 'package:tuneberth/features/library/data/local_metadata_reader.dart';
import 'package:tuneberth/features/library/data/tuneberth_library_repository.dart';
import 'package:tuneberth/features/library/domain/library_catalog_snapshot.dart';
import 'package:tuneberth/features/library/domain/music_playlist.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/library/presentation/library_controller.dart';

const _local = MusicTrack(
  id: 'local:catalog-song',
  sourceId: '/fixture/library',
  sourceType: MusicSourceType.local,
  title: 'Local catalog song',
  fileName: 'Local.flac',
  extension: 'flac',
  filePath: '/fixture/library/Local.flac',
);

const _offline = MusicTrack(
  id: 'offline:catalog-copy',
  sourceId: 'catalog-cloud-song',
  sourceType: MusicSourceType.offline,
  title: 'Downloaded catalog song',
  fileName: 'Downloaded.flac',
  extension: 'flac',
  filePath: '/fixture/offline/Downloaded.flac',
);

class _Gate {
  _Gate() {
    addTearDown(open);
  }

  final entered = Completer<void>();
  final _release = Completer<void>();
  Future<void> hold() {
    entered.complete();
    return _release.future;
  }

  void open() {
    if (!_release.isCompleted) _release.complete();
  }
}

class _SnapshotGate extends _Gate {
  LibraryCatalogSnapshot? snapshot;

  Future<void> holdSnapshot(LibraryCatalogSnapshot value) {
    snapshot = value;
    return hold();
  }
}

class _ProjectionRepository extends TuneberthLibraryRepository {
  _ProjectionRepository({
    required super.database,
    required Open115Gateway gateway,
  }) : super(
         cloudGateway: gateway,
         localScanner: LocalLibraryScanner(
           metadataReader: LocalMetadataReader(),
         ),
       );

  _SnapshotGate? nextRead;
  _Gate? nextPlaylistOrder;
  final playlistOrderWrites = <List<String>>[];
  bool failNextRead = false;
  int snapshotLoads = 0;
  int separateTrackLoads = 0;
  int separateFavoriteLoads = 0;
  int separatePlaylistLoads = 0;
  int offlineProjectionWrites = 0;

  @override
  Future<LibraryCatalogSnapshot> loadCatalogSnapshot() async {
    snapshotLoads++;
    if (failNextRead) {
      failNextRead = false;
      throw const LibraryCatalogUnavailableException();
    }
    final gate = nextRead;
    nextRead = null;
    final snapshot = await super.loadCatalogSnapshot();
    await gate?.holdSnapshot(snapshot);
    return snapshot;
  }

  @override
  Future<List<MusicTrack>> loadAllRawTracks() async {
    separateTrackLoads++;
    return super.loadAllRawTracks();
  }

  @override
  Future<Set<String>> getFavoriteIds() async {
    separateFavoriteLoads++;
    return super.getFavoriteIds();
  }

  @override
  Future<List<MusicPlaylist>> getPlaylists() async {
    separatePlaylistLoads++;
    return super.getPlaylists();
  }

  @override
  Future<void> syncOfflineTracks(List<MusicTrack> tracks) async {
    offlineProjectionWrites++;
    await super.syncOfflineTracks(tracks);
  }

  @override
  Future<void> setPlaylistTrackOrder(
    int playlistId,
    List<String> trackIds,
  ) async {
    playlistOrderWrites.add(List.of(trackIds));
    final gate = nextPlaylistOrder;
    nextPlaylistOrder = null;
    await gate?.hold();
    await super.setPlaylistTrackOrder(playlistId, trackIds);
  }
}

Map<String, (int, int, DateTime)> _historyById(
  List<PlayHistoryEntry> entries,
) => {
  for (final entry in entries)
    entry.trackId: (entry.lastPositionMs, entry.playCount, entry.lastPlayedAt),
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory directory;
  late MusicDatabase reader;
  late MusicDatabase owner;
  late Open115Client client;
  late AuthSession auth;
  late Open115Gateway gateway;
  late _ProjectionRepository repository;
  late LibraryController controller;
  late int savedPlaylistId;
  late bool readerClosed;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('tuneberth_catalog_ui_');
    final path = p.join(directory.path, 'library.sqlite');
    reader = await MusicDatabase.open(customPath: path);
    owner = await MusicDatabase.open(customPath: path);
    readerClosed = false;
    client = Open115Client(
      httpClient: MockClient((_) async {
        throw StateError('Catalog projection must not request network access');
      }),
    );
    auth = AuthSession(tokenStore: InMemoryTokenStore(), client: client);
    gateway = Open115Gateway(authSession: auth, client: client);
    repository = _ProjectionRepository(database: reader, gateway: gateway);
    controller = LibraryController(authSession: auth, repository: repository);

    await owner.upsertTracks([_local, _offline]);
    await owner.setFavorite(_local.id, true);
    savedPlaylistId = await owner.createPlaylistWithTracks(
      'Saved catalog order',
      [_offline.id, _local.id],
    );
    await owner.recordPlayback(
      _offline.id,
      positionMs: 12345,
      incrementPlayCount: true,
    );
  });

  tearDown(() async {
    await controller.close();
    gateway.dispose();
    auth.dispose();
    client.dispose();
    if (!readerClosed) await reader.close();
    await owner.close();
    await directory.delete(recursive: true);
  });

  void expectProjection(LibraryCatalogSnapshot snapshot) {
    expect(controller.catalogRevision, snapshot.revision);
    expect(
      {for (final track in controller.rawTracks) track.id: track.title},
      {for (final track in snapshot.tracks) track.id: track.title},
    );
    expect(controller.favoriteIds, snapshot.favoriteIds);
    expect(
      {
        for (final playlist in controller.playlists)
          playlist.id: [playlist.name, ...playlist.trackIds],
      },
      {
        for (final playlist in snapshot.playlists)
          playlist.id: [playlist.name, ...playlist.trackIds],
      },
    );
  }

  void expectAtomicReadOnlyPath() {
    expect(repository.separateTrackLoads, 0);
    expect(repository.separateFavoriteLoads, 0);
    expect(repository.separatePlaylistLoads, 0);
    expect(repository.offlineProjectionWrites, 0);
  }

  test('initialization publishes one committed catalog snapshot', () async {
    expect(controller.catalogRevision, -1);

    await controller.initialize();

    expectProjection(await owner.getCatalogSnapshot());
    expect(repository.snapshotLoads, 1);
    expectAtomicReadOnlyPath();
  });

  test('a second connection commit reloads read-only and preserves links and history', () async {
    await controller.initialize();
    final initialRevision = controller.catalogRevision;
    final added = _offline.copyWith(
      id: 'offline:owner-new-copy',
      sourceId: 'owner-new-copy',
      title: 'New owner copy',
      filePath: '/fixture/offline/New.flac',
    );
    await owner.upsertTracks([
      _offline.copyWith(title: 'Metadata updated by owner'),
      added,
    ]);
    await owner.setFavorite(added.id, true);
    final addedPlaylist = await owner.createPlaylistWithTracks(
      'Owner additions',
      [added.id, _offline.id],
    );
    await owner.recordPlayback(
      _offline.id,
      positionMs: 54321,
      incrementPlayCount: true,
    );
    final committed = await owner.getCatalogSnapshot();
    final historyBefore = _historyById(await owner.getRecentHistory());
    expect(committed.revision, greaterThan(initialRevision));
    expect(controller.rawTracks, hasLength(2));
    var notifications = 0;
    controller.addListener(() => notifications++);

    await controller.reloadCatalog(minimumRevision: committed.revision);

    expectProjection(committed);
    expect(notifications, greaterThan(0));
    expect(
      controller.playlists
          .singleWhere((playlist) => playlist.id == savedPlaylistId)
          .trackIds,
      [_offline.id, _local.id],
    );
    expect(
      controller.playlists
          .singleWhere((playlist) => playlist.id == addedPlaylist)
          .trackIds,
      [added.id, _offline.id],
    );
    expect(controller.favoriteTracks.map((track) => track.id).toSet(), {
      _local.id,
      added.id,
    });
    expect(await owner.getCatalogRevision(), committed.revision);
    expect(_historyById(await reader.getRecentHistory()), historyBefore);
    expectAtomicReadOnlyPath();
  });

  test(
    'an older snapshot arriving last cannot roll back a newer projection',
    () async {
      await controller.initialize();
      final olderRevision = controller.catalogRevision;
      final oldRead = _SnapshotGate();
      repository.nextRead = oldRead;
      final olderReload = controller.reloadCatalog(
        minimumRevision: olderRevision,
      );
      await oldRead.entered.future;
      expect(oldRead.snapshot!.revision, olderRevision);
      await owner.upsertTracks([
        _offline.copyWith(title: 'Newest owner title'),
      ]);
      await owner.setFavorite(_offline.id, true);
      final committed = await owner.getCatalogSnapshot();

      await controller.reloadCatalog(minimumRevision: committed.revision);
      expectProjection(committed);
      oldRead.open();
      await olderReload;

      expectProjection(committed);
      expectAtomicReadOnlyPath();
    },
  );

  test(
    'an unmet minimum revision fails without replacing the last projection',
    () async {
      await controller.initialize();
      final saved = await owner.getCatalogSnapshot();
      final tracksRevision = controller.tracksRevision;
      final favoritesRevision = controller.favoritesRevision;

      await expectLater(
        controller.reloadCatalog(minimumRevision: saved.revision + 1),
        throwsA(isA<LibraryCatalogUnavailableException>()),
      );

      expectProjection(saved);
      expect(controller.tracksRevision, tracksRevision);
      expect(controller.favoritesRevision, favoritesRevision);
      expect(await owner.getCatalogRevision(), saved.revision);
      expectAtomicReadOnlyPath();

      await owner.upsertTracks([
        _local.copyWith(title: 'Later committed title'),
      ]);
      final committed = await owner.getCatalogSnapshot();
      await controller.reloadCatalog(minimumRevision: committed.revision);
      expectProjection(committed);
    },
  );

  test(
    'a discarded read cannot acknowledge its minimum when a newer reload fails',
    () async {
      await controller.initialize();
      final saved = await owner.getCatalogSnapshot();
      await owner.upsertTracks([
        _offline.copyWith(title: 'Committed but not projected'),
      ]);
      final committed = await owner.getCatalogSnapshot();
      final oldRead = _SnapshotGate();
      repository.nextRead = oldRead;
      final olderReload = controller.reloadCatalog(
        minimumRevision: committed.revision,
      );
      await oldRead.entered.future;
      expect(oldRead.snapshot!.revision, committed.revision);
      repository.failNextRead = true;

      await expectLater(
        controller.reloadCatalog(minimumRevision: committed.revision),
        throwsA(isA<LibraryCatalogUnavailableException>()),
      );
      final oldFailure = expectLater(
        olderReload,
        throwsA(isA<LibraryCatalogUnavailableException>()),
      );
      oldRead.open();
      await oldFailure;

      expectProjection(saved);
      expectAtomicReadOnlyPath();
      await controller.reloadCatalog(minimumRevision: committed.revision);
      expectProjection(committed);
    },
  );

  test(
    'close drains a pending read without publishing its late snapshot',
    () async {
      await controller.initialize();
      final saved = await owner.getCatalogSnapshot();
      final oldRead = _SnapshotGate();
      repository.nextRead = oldRead;
      final reloading = controller.reloadCatalog(
        minimumRevision: saved.revision,
      );
      await oldRead.entered.future;
      var notifications = 0;
      controller.addListener(() => notifications++);
      final rejected = expectLater(
        reloading,
        throwsA(isA<LibraryCatalogUnavailableException>()),
      );
      var closed = false;
      final closing = controller.close().then((_) => closed = true);
      await Future<void>.delayed(Duration.zero);
      expect(closed, isFalse);

      oldRead.open();
      await Future.wait([closing, rejected]);

      expect(closed, isTrue);
      expect(notifications, 0);
      expectProjection(saved);
      expect(await owner.getCatalogRevision(), saved.revision);
      expectAtomicReadOnlyPath();
    },
  );

  test(
    'a disconnected reader preserves its projection and the other connection',
    () async {
      await controller.initialize();
      final saved = await owner.getCatalogSnapshot();
      final historyBefore = _historyById(await owner.getRecentHistory());
      await reader.close();
      readerClosed = true;

      await expectLater(
        controller.reloadCatalog(minimumRevision: saved.revision),
        throwsA(anything),
      );

      expectProjection(saved);
      expect(await owner.getCatalogRevision(), saved.revision);
      expect(_historyById(await owner.getRecentHistory()), historyBefore);
      await owner.upsertTracks([
        _offline.copyWith(title: 'Owner still connected'),
      ]);
      expect(
        (await owner.getTrackById(_offline.id))!.title,
        'Owner still connected',
      );
      expectAtomicReadOnlyPath();
    },
  );

  for (final favorite in [false, true]) {
    test(
      'an old read cannot undo a favorite ${favorite ? 'addition' : 'removal'} committed while it was pending',
      () async {
        await owner.setFavorite(_offline.id, !favorite);
        await controller.initialize();
        final oldRead = _SnapshotGate();
        repository.nextRead = oldRead;
        final reloading = controller.reloadCatalog(
          minimumRevision: controller.catalogRevision,
        );
        await oldRead.entered.future;
        expect(oldRead.snapshot!.favoriteIds.contains(_offline.id), !favorite);

        await controller.setFavorites([_offline.id], favorite);
        expect(controller.isFavorite(_offline.id), favorite);
        oldRead.open();
        await reloading;

        expectProjection(await owner.getCatalogSnapshot());
        expect(controller.isFavorite(_offline.id), favorite);
        expect((await owner.getFavoriteIds()).contains(_offline.id), favorite);
        expect(controller.favoriteIds.contains(_local.id), isTrue);
        expect(
          controller.playlists
              .singleWhere((playlist) => playlist.id == savedPlaylistId)
              .trackIds,
          [_offline.id, _local.id],
        );
        expectAtomicReadOnlyPath();
      },
    );
  }

  test('an owner row and a concurrent favorite edit both appear after one requested reload', () async {
    await controller.initialize();
    final added = _offline.copyWith(
      id: 'offline:owner-row-during-ui-edit',
      sourceId: 'owner-row-during-ui-edit',
      title: 'Owner copy awaiting UI confirmation',
      filePath: '/fixture/offline/Concurrent.flac',
    );
    await owner.upsertTracks([added]);
    final ownerRevision = await owner.getCatalogRevision();
    final oldRead = _SnapshotGate();
    repository.nextRead = oldRead;
    final reloading = controller.reloadCatalog(minimumRevision: ownerRevision);
    await oldRead.entered.future;
    expect(
      oldRead.snapshot!.tracks.any((track) => track.id == added.id),
      isTrue,
    );
    expect(oldRead.snapshot!.favoriteIds, contains(_local.id));
    expect(controller.rawTracks.any((track) => track.id == added.id), isFalse);

    await controller.setFavorites([_local.id], false);
    expect(controller.isFavorite(_local.id), isFalse);
    oldRead.open();
    await reloading;

    expectProjection(await owner.getCatalogSnapshot());
    expect(controller.rawTracks.any((track) => track.id == added.id), isTrue);
    expect(controller.isFavorite(_local.id), isFalse);
    expect(controller.catalogRevision, greaterThanOrEqualTo(ownerRevision));
    expectAtomicReadOnlyPath();
  });

  for (final reverse in [false, true]) {
    test(
      'queued playlist moves compute from the committed prior order ${reverse ? 'last to first' : 'first to last'}',
      () async {
        final third = _offline.copyWith(
          id: 'offline:third-playlist-copy',
          sourceId: 'third-playlist-copy',
          title: 'Third playlist song',
          filePath: '/fixture/offline/Third.flac',
        );
        await owner.upsertTracks([third]);
        await owner.addTracksToPlaylist(savedPlaylistId, [third.id]);
        await controller.initialize();
        final order = _Gate();
        repository.nextPlaylistOrder = order;
        final first = controller.movePlaylistTrack(
          savedPlaylistId,
          reverse ? 2 : 0,
          reverse ? 0 : 2,
        );
        await order.entered.future;
        final second = controller.movePlaylistTrack(
          savedPlaylistId,
          reverse ? 0 : 2,
          reverse ? 2 : 0,
        );
        order.open();
        await Future.wait([first, second]);

        final original = [_offline.id, _local.id, third.id];
        expect(repository.playlistOrderWrites, [
          reverse
              ? [third.id, _offline.id, _local.id]
              : [_local.id, third.id, _offline.id],
          original,
        ]);
        expect(
          controller.playlists
              .singleWhere((playlist) => playlist.id == savedPlaylistId)
              .trackIds,
          original,
        );
        expect(
          (await owner.getPlaylists())
              .singleWhere((playlist) => playlist.id == savedPlaylistId)
              .trackIds,
          original,
        );
      },
    );
  }
}
