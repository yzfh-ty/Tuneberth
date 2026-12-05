import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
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
import 'package:tuneberth/features/library/domain/music_playlist.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/library/presentation/library_controller.dart';
import 'package:tuneberth/features/offline/data/offline_download_manager.dart';
import 'package:tuneberth/features/offline/data/offline_owner_downloads.dart';
import 'package:tuneberth/features/offline/data/offline_owner_endpoint.dart';
import 'package:tuneberth/features/offline/domain/offline_downloads.dart';
import 'package:tuneberth/features/offline/domain/offline_owner_protocol.dart';
import 'package:tuneberth/features/playback/domain/playback_source.dart';

const _local = MusicTrack(
  id: 'local:owner-catalog-preserved',
  sourceId: '/fixture/local',
  sourceType: MusicSourceType.local,
  title: 'Local song kept by the UI',
  fileName: 'Local.flac',
  extension: 'flac',
  filePath: '/fixture/local/Local.flac',
);

const _identity = OfflineOwnerIdentity(
  bootId: 'catalog-integration-owner',
  authorizationGeneration: 9,
  accountId: 'catalog-account',
);

class _UiRepository extends TuneberthLibraryRepository {
  _UiRepository({required super.database, required Open115Gateway gateway})
    : super(
        cloudGateway: gateway,
        localScanner: LocalLibraryScanner(
          metadataReader: LocalMetadataReader(),
        ),
      );

  int offlineProjectionWrites = 0;

  @override
  Future<void> syncOfflineTracks(List<MusicTrack> tracks) async {
    offlineProjectionWrites++;
    throw StateError(
      'The UI must reload the owner catalog without rewriting it',
    );
  }
}

class _ControlledConnection implements OfflineOwnerConnection {
  _ControlledConnection(this.inner);

  final OfflineOwnerConnection inner;
  bool unavailable = false;
  int? staleCatalogRevision;
  int executedCommands = 0;

  @override
  Stream<void> get invalidations => inner.invalidations;

  @override
  Future<OfflineOwnerPage> readPage({
    String? snapshotId,
    int offset = 0,
  }) async {
    if (unavailable) throw const OfflineDownloadsUnavailableException();
    final page = await inner.readPage(snapshotId: snapshotId, offset: offset);
    return OfflineOwnerPage(
      snapshotId: page.snapshotId,
      identity: page.identity,
      revision: page.revision,
      catalogRevision: staleCatalogRevision ?? page.catalogRevision,
      offset: page.offset,
      totalEntries: page.totalEntries,
      entries: page.entries,
      storageQuotaBytes: page.storageQuotaBytes,
      storageCommittedBytes: page.storageCommittedBytes,
    );
  }

  @override
  Future<void> releaseSnapshot(String snapshotId) =>
      inner.releaseSnapshot(snapshotId);

  @override
  Future<OfflineOwnerReceipt> execute(OfflineOwnerCommand command) {
    if (unavailable) throw const OfflineDownloadsUnavailableException();
    executedCommands++;
    return inner.execute(command);
  }

  @override
  Future<void> detach() => inner.detach();
}

Map<String, (int, int, DateTime)> _history(List<PlayHistoryEntry> entries) => {
  for (final entry in entries)
    entry.trackId: (entry.lastPositionMs, entry.playCount, entry.lastPlayedAt),
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('real owner download and removal reload two-connection UI without rewriting associations', () async {
    final directory = await Directory.systemTemp.createTemp(
      'tuneberth_owner_catalog_',
    );
    final databasePath = p.join(directory.path, 'library.sqlite');
    final ownerDatabase = await MusicDatabase.open(customPath: databasePath);
    final uiDatabase = await MusicDatabase.open(customPath: databasePath);
    final bytes = List<int>.generate(256, (index) => index);
    final cloud = MusicTrack(
      id: '115:owner-catalog-song',
      sourceId: 'owner-catalog-song',
      sourceType: MusicSourceType.cloud115,
      title: 'Cloud song kept beside its offline copy',
      fileName: 'Cloud.flac',
      extension: 'flac',
      fileSize: bytes.length,
      sha1: sha1.convert(bytes).toString(),
    );
    await ownerDatabase.upsertTracks([_local, cloud]);
    await ownerDatabase.setFavorites([_local.id, cloud.id], true);
    final savedPlaylist = await ownerDatabase.createPlaylistWithTracks(
      'Existing local and cloud songs',
      [_local.id, cloud.id],
    );
    for (final track in [_local, cloud]) {
      await ownerDatabase.recordPlayback(
        track.id,
        positionMs: 1234,
        incrementPlayCount: true,
      );
    }
    final originalHistory = _history(await ownerDatabase.getRecentHistory());
    final client = Open115Client(
      httpClient: MockClient((_) async {
        throw StateError('Catalog projection must not request a 115 API');
      }),
    );
    final auth = AuthSession(tokenStore: InMemoryTokenStore(), client: client);
    final gateway = Open115Gateway(authSession: auth, client: client);
    final repository = _UiRepository(database: uiDatabase, gateway: gateway);
    final controller = LibraryController(
      authSession: auth,
      repository: repository,
    );
    final body = StreamController<List<int>>();
    final listening = Completer<void>();
    body.onListen = () => listening.complete();
    var requests = 0;
    final ownerCatalogWrites = <Set<String>>[];
    final manager = OfflineDownloadManager(
      directory: Directory(p.join(directory.path, 'offline')),
      accountId: () => _identity.accountId,
      sessionEpoch: () => 7,
      authorizationGeneration: () => _identity.authorizationGeneration,
      requireCatalogSync: true,
      resolveSource: (track, _) async => PlaybackSource(
        trackId: track.id,
        uri: Uri.https('catalog-audio.invalid', '/download'),
      ),
      clientFactory: () => MockClient.streaming((_, _) async {
        requests++;
        return http.StreamedResponse(
          body.stream,
          200,
          contentLength: bytes.length,
        );
      }),
      onCompletedTracksChanged: (tracks) async {
        ownerCatalogWrites.add({for (final track in tracks) track.id});
        await ownerDatabase.syncTracksForSource(
          MusicSourceType.offline,
          tracks,
        );
      },
    );
    final endpoint = OfflineOwnerEndpoint(
      downloads: manager,
      identity: () => _identity,
      catalogRevision: ownerDatabase.getCatalogRevision,
    );
    final transport = _ControlledConnection(endpoint.attach());
    final catalogReloads = <int>[];
    final facade = OfflineOwnerDownloads(
      transport,
      reloadCatalog: (minimumRevision) async {
        catalogReloads.add(minimumRevision);
        await controller.reloadCatalog(minimumRevision: minimumRevision);
      },
    );
    addTearDown(() async {
      await facade.detach();
      facade.dispose();
      await endpoint.close();
      await manager.close();
      if (!body.isClosed) unawaited(body.close());
      await controller.close();
      gateway.dispose();
      auth.dispose();
      client.dispose();
      await uiDatabase.close();
      await ownerDatabase.close();
      await directory.delete(recursive: true);
    });
    await controller.initialize();
    await manager.initialize();
    await facade.refresh();
    expect(facade.connectionState, OfflineConnectionState.ready);

    await facade.enqueue(cloud);
    await listening.future;
    expect(controller.rawTracks.any((track) => track.isOffline), isFalse);
    body.add(bytes.sublist(0, 128));
    body.add(bytes.sublist(128));
    await body.close();
    await manager.waitForIdle();
    await facade.refresh();

    final download = facade.entryFor(cloud)!;
    final offline = download.localTrack;
    expect(download.isComplete, isTrue);
    expect(download.authorizationGeneration, _identity.authorizationGeneration);
    expect(await File(download.filePath).readAsBytes(), bytes);
    expect(requests, 1);
    expect(controller.rawTracks.map((track) => track.id).toSet(), {
      _local.id,
      cloud.id,
      offline.id,
    });
    expect(ownerCatalogWrites.last, {offline.id});
    expect(repository.offlineProjectionWrites, 0);
    expect(controller.catalogRevision, facade.catalogRevision);

    await controller.setFavorites([offline.id], true);
    await controller.addTracksToPlaylist(savedPlaylist, [offline.id]);
    final offlinePlaylist = await controller.createPlaylistWithTracks(
      'Explicit offline selection',
      [offline.id, cloud.id],
    );
    await uiDatabase.recordPlayback(
      offline.id,
      positionMs: 4567,
      incrementPlayCount: true,
    );
    await facade.refresh();
    final confirmedEntries = facade.entries;
    final confirmedRevision = facade.catalogRevision!;
    final confirmedHistory = _history(await ownerDatabase.getRecentHistory());
    final ownerWritesBeforeFailure = ownerCatalogWrites.length;
    final commandsBeforeFailure = transport.executedCommands;

    Future<void> expectAllAssociations() async {
      expect(
        (await ownerDatabase.getAllTracks()).map((track) => track.id).toSet(),
        {_local.id, cloud.id, offline.id},
      );
      expect(await ownerDatabase.getFavoriteIds(), {
        _local.id,
        cloud.id,
        offline.id,
      });
      final playlists = await ownerDatabase.getPlaylists();
      expect(
        playlists.singleWhere((item) => item.id == savedPlaylist).trackIds,
        [_local.id, cloud.id, offline.id],
      );
      expect(
        playlists.singleWhere((item) => item.id == offlinePlaylist).trackIds,
        [offline.id, cloud.id],
      );
      expect(
        _history(await ownerDatabase.getRecentHistory()),
        confirmedHistory,
      );
      expect(
        controller.rawTracks.any((track) => track.id == offline.id),
        isTrue,
      );
      expect(controller.isFavorite(offline.id), isTrue);
      expect(repository.offlineProjectionWrites, 0);
    }

    transport.unavailable = true;
    await expectLater(
      facade.refresh(),
      throwsA(isA<OfflineDownloadsUnavailableException>()),
    );
    expect(facade.connectionState, OfflineConnectionState.unavailable);
    expect(identical(facade.entries, confirmedEntries), isTrue);
    await expectLater(
      facade.remove(download.id),
      throwsA(isA<OfflineDownloadsUnavailableException>()),
    );
    await expectAllAssociations();

    transport.unavailable = false;
    await facade.refresh();
    transport.staleCatalogRevision = confirmedRevision - 1;
    await expectLater(
      facade.refresh(),
      throwsA(isA<OfflineOwnerProtocolException>()),
    );
    expect(facade.connectionState, OfflineConnectionState.unavailable);
    expect(facade.catalogRevision, confirmedRevision);
    await expectAllAssociations();
    expect(ownerCatalogWrites.length, ownerWritesBeforeFailure);
    expect(transport.executedCommands, commandsBeforeFailure);
    expect(await ownerDatabase.getCatalogRevision(), confirmedRevision);

    transport.staleCatalogRevision = null;
    await facade.refresh();
    await facade.remove(download.id);

    expect(facade.connectionState, OfflineConnectionState.ready);
    expect(facade.entries, isEmpty);
    expect(await File(download.filePath).exists(), isFalse);
    expect(ownerCatalogWrites.last, isEmpty);
    expect(repository.offlineProjectionWrites, 0);
    expect(controller.rawTracks.map((track) => track.id).toSet(), {
      _local.id,
      cloud.id,
    });
    expect(controller.favoriteIds, {_local.id, cloud.id});
    expect(await ownerDatabase.getFavoriteIds(), {_local.id, cloud.id});
    final afterRemoval = await ownerDatabase.getPlaylists();
    expect(
      afterRemoval.singleWhere((item) => item.id == savedPlaylist).trackIds,
      [_local.id, cloud.id],
    );
    expect(
      afterRemoval.singleWhere((item) => item.id == offlinePlaylist).trackIds,
      [cloud.id],
    );
    expect(_history(await ownerDatabase.getRecentHistory()), originalHistory);
    expect(_history(await uiDatabase.getRecentHistory()), originalHistory);
    expect(
      controller.catalogRevision,
      await ownerDatabase.getCatalogRevision(),
    );
    expect(facade.catalogRevision, controller.catalogRevision);
    expect(catalogReloads.last, controller.catalogRevision);
    expect(requests, 1);
  });
}
