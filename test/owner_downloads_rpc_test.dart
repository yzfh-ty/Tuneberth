import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:tuneberth/core/auth/auth_session.dart';
import 'package:tuneberth/core/auth/token_store.dart';
import 'package:tuneberth/core/network/open115_client.dart';
import 'package:tuneberth/core/network/open115_gateway.dart';
import 'package:tuneberth/core/owner/owner_client.dart';
import 'package:tuneberth/core/owner/owner_downloads.dart';
import 'package:tuneberth/core/owner/owner_rpc.dart';
import 'package:tuneberth/core/owner/owner_wire.dart';
import 'package:tuneberth/core/storage/music_database.dart';
import 'package:tuneberth/features/library/data/local_library_scanner.dart';
import 'package:tuneberth/features/library/data/local_metadata_reader.dart';
import 'package:tuneberth/features/library/data/tuneberth_library_repository.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/library/presentation/library_controller.dart';
import 'package:tuneberth/features/offline/data/offline_download_manager.dart';
import 'package:tuneberth/features/offline/data/offline_owner_downloads.dart';
import 'package:tuneberth/features/offline/data/offline_owner_endpoint.dart';
import 'package:tuneberth/features/offline/domain/offline_download.dart';
import 'package:tuneberth/features/offline/domain/offline_downloads.dart';
import 'package:tuneberth/features/offline/domain/offline_owner_protocol.dart';
import 'package:tuneberth/features/playback/domain/playback_source.dart';

const _identity = OfflineOwnerIdentity(
  bootId: 'serialized-download-owner',
  authorizationGeneration: 9,
  accountId: 'account',
);
const _local = MusicTrack(
  id: 'local:kept',
  sourceId: '/fixture/local',
  sourceType: MusicSourceType.local,
  title: 'Local kept',
  filePath: '/fixture/local.flac',
);
const _cloud = MusicTrack(
  id: '115:rpc-download',
  sourceId: 'rpc-download',
  sourceType: MusicSourceType.cloud115,
  title: 'Cloud kept',
  fileName: 'Cloud.flac',
  extension: 'flac',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('serialized owner download and catalog ACK preserve UI associations across loss and removal', () async {
    final directory = await Directory.systemTemp.createTemp(
      'tuneberth_owner_rpc_',
    );
    final path = p.join(directory.path, 'library.sqlite');
    final ownerDatabase = await MusicDatabase.open(customPath: path);
    final uiDatabase = await MusicDatabase.open(customPath: path);
    final bytes = List<int>.generate(256, (index) => index);
    // Larger than a platform frame, while remaining within supported metadata.
    final cloud = _cloud.copyWith(
      fileSize: bytes.length,
      sha1: sha1.convert(bytes).toString(),
      lyrics: '[00:00.00]${'词' * 180000}',
    );
    await ownerDatabase.upsertTracks([_local, cloud]);
    await ownerDatabase.setFavorites([_local.id, cloud.id], true);
    final playlistId = await ownerDatabase.createPlaylistWithTracks(
      'Kept order',
      [_local.id, cloud.id],
    );
    await ownerDatabase.recordPlayback(
      _local.id,
      positionMs: 1234,
      incrementPlayCount: true,
    );
    final api = Open115Client(
      httpClient: MockClient(
        (_) async => throw StateError('No real 115 API is expected'),
      ),
    );
    final auth = AuthSession(tokenStore: InMemoryTokenStore(), client: api);
    final gateway = Open115Gateway(authSession: auth, client: api);
    final repository = _UiRepository(database: uiDatabase, gateway: gateway);
    final library = LibraryController(
      authSession: auth,
      repository: repository,
    );
    final body = StreamController<List<int>>();
    final listening = Completer<void>();
    body.onListen = () => listening.complete();
    var requests = 0;
    var catalogWrites = 0;
    final manager = OfflineDownloadManager(
      directory: Directory(p.join(directory.path, 'offline')),
      accountId: () => _identity.accountId,
      sessionEpoch: () => 7,
      authorizationGeneration: () => _identity.authorizationGeneration,
      requireCatalogSync: true,
      resolveSource: (track, _) async => PlaybackSource(
        trackId: track.id,
        uri: Uri.https('audio.invalid', '/download'),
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
        catalogWrites++;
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
    final loop = _Loopback(endpoint);
    final reloads = <int>[];
    final facade = OfflineOwnerDownloads(
      loop.connection,
      reloadCatalog: (minimum) async {
        reloads.add(minimum);
        await library.reloadCatalog(minimumRevision: minimum);
      },
    );
    addTearDown(() async {
      await facade.detach();
      facade.dispose();
      await loop.close();
      await endpoint.close();
      await manager.close();
      if (!body.isClosed) unawaited(body.close());
      await library.close();
      gateway.dispose();
      auth.dispose();
      api.dispose();
      await uiDatabase.close();
      await ownerDatabase.close();
      await directory.delete(recursive: true);
    });
    await library.initialize();
    await manager.initialize();
    await facade.refresh();
    await facade.enqueue(cloud);
    await listening.future;
    body.add(bytes.sublist(0, 128));
    body.add(bytes.sublist(128));
    await body.close();
    await manager.waitForIdle();
    await facade.refresh();

    final download = facade.entryFor(cloud)!;
    final offline = download.localTrack;
    expect(download.isComplete, isTrue);
    expect(download.track.lyrics, cloud.lyrics);
    expect(await File(download.filePath).readAsBytes(), bytes);
    expect(
      (await facade.resolveLocalSource(offline))!.uri,
      Uri.file(download.filePath),
    );
    expect(loop.transport.maximumRequestChunks, greaterThan(1));
    expect(loop.transport.maximumResultChunks, greaterThan(1));
    expect(library.rawTracks.map((track) => track.id).toSet(), {
      _local.id,
      cloud.id,
      offline.id,
    });
    expect(library.catalogRevision, facade.catalogRevision);
    expect(repository.offlineWrites, 0);

    await library.setFavorites([offline.id], true);
    await library.addTracksToPlaylist(playlistId, [offline.id]);
    await uiDatabase.recordPlayback(
      offline.id,
      positionMs: 4567,
      incrementPlayCount: true,
    );
    await facade.refresh();
    final confirmed = facade.entries;
    final confirmedRevision = facade.catalogRevision;
    final writesBeforeLoss = catalogWrites;
    loop.transport.unavailable = true;
    await expectLater(
      facade.refresh(),
      throwsA(isA<OwnerUnavailableException>()),
    );
    expect(facade.connectionState, OfflineConnectionState.unavailable);
    expect(identical(facade.entries, confirmed), isTrue);
    expect(facade.catalogRevision, confirmedRevision);
    expect(await ownerDatabase.getFavoriteIds(), {
      _local.id,
      cloud.id,
      offline.id,
    });
    expect((await ownerDatabase.getPlaylists()).single.trackIds, [
      _local.id,
      cloud.id,
      offline.id,
    ]);
    expect(catalogWrites, writesBeforeLoss);
    expect(repository.offlineWrites, 0);

    loop.transport.unavailable = false;
    await facade.refresh();
    await facade.remove(download.id);
    expect(facade.entries, isEmpty);
    expect(await File(download.filePath).exists(), isFalse);
    expect(library.rawTracks.map((track) => track.id).toSet(), {
      _local.id,
      cloud.id,
    });
    expect(await ownerDatabase.getFavoriteIds(), {_local.id, cloud.id});
    expect((await ownerDatabase.getPlaylists()).single.trackIds, [
      _local.id,
      cloud.id,
    ]);
    final history = await ownerDatabase.getRecentHistory();
    expect(history.single.trackId, _local.id);
    expect(history.single.lastPositionMs, 1234);
    expect(repository.offlineWrites, 0);
    expect(requests, 1);
    expect(reloads.last, await ownerDatabase.getCatalogRevision());
  });

  test('serialized frozen pages retain all entries and large lyrics', () async {
    final downloads = _Downloads();
    downloads.rows = List.generate(
      130,
      (index) => _entry('$index', lyrics: index == 0 ? '词' * 180000 : ''),
    );
    final endpoint = OfflineOwnerEndpoint(
      downloads: downloads,
      identity: () => _identity,
      catalogRevision: () async => 5,
    );
    final loop = _Loopback(endpoint);
    final facade = OfflineOwnerDownloads(
      loop.connection,
      reloadCatalog: (_) async {},
    );
    addTearDown(() async {
      await facade.detach();
      facade.dispose();
      await loop.close();
      await endpoint.close();
      downloads.dispose();
    });
    await facade.refresh();
    expect(facade.entries, hasLength(130));
    expect(
      facade.entries.map((entry) => entry.id),
      List.generate(130, (index) => '$index'),
    );
    expect(
      facade.entries.first.track.lyrics,
      downloads.rows.first.track.lyrics,
    );
    expect(
      loop.operations
          .where((operation) => operation == 'downloads.page')
          .length,
      greaterThanOrEqualTo(2),
    );
    expect(loop.transport.maximumResultChunks, greaterThan(1));
  });

  test('metadata beyond one wire message uses complete frozen pages and actual offsets', () async {
    final original = List.generate(
      36,
      (index) => _entry('$index', lyrics: '[00:00.00]$index${'词' * 180000}'),
    );
    expect(
      original.fold<int>(
        0,
        (bytes, entry) => bytes + utf8.encode(entry.track.lyrics).length,
      ),
      greaterThan(OwnerWire.maximumMessageBytes),
    );
    final downloads = _Downloads()..rows = original;
    final endpoint = OfflineOwnerEndpoint(
      downloads: downloads,
      identity: () => _identity,
      catalogRevision: () async => 5,
    );
    final loop = _Loopback(endpoint);
    OfflineOwnerDownloads? facade;
    addTearDown(() async {
      await facade?.detach();
      facade?.dispose();
      await loop.close();
      await endpoint.close();
      downloads.dispose();
    });

    final first = await loop.connection.readPage();
    expect(first.totalEntries, original.length);
    // All rows would fit the entry-count limit. The byte budget must stop
    // before that limit without truncating a row or skipping the next one.
    expect(first.entries, isNotEmpty);
    expect(first.entries.length, lessThan(original.length));
    expect(first.entries.length, lessThan(OfflineOwnerPage.pageSize));
    final frozen = <OfflineDownload>[...first.entries];
    downloads.replaceRows([_entry('new-live-row', lyrics: 'updated')]);
    while (frozen.length < first.totalEntries) {
      final offset = frozen.length;
      final page = await loop.connection.readPage(
        snapshotId: first.snapshotId,
        offset: offset,
      );
      expect(page.offset, offset);
      expect(page.snapshotId, first.snapshotId);
      expect(page.identity.matches(first.identity), isTrue);
      expect(page.revision, first.revision);
      expect(page.catalogRevision, first.catalogRevision);
      expect(page.totalEntries, first.totalEntries);
      expect(page.entries, isNotEmpty);
      frozen.addAll(page.entries);
    }
    expect(frozen.map((entry) => entry.id), original.map((entry) => entry.id));
    expect(
      frozen.map((entry) => entry.track.lyrics),
      original.map((entry) => entry.track.lyrics),
    );
    await loop.connection.releaseSnapshot(first.snapshotId);
    final current = await loop.connection.readPage();
    expect(current.entries.single.id, 'new-live-row');
    expect(current.revision, greaterThan(first.revision));
    await loop.connection.releaseSnapshot(current.snapshotId);

    downloads.replaceRows(original);
    facade = OfflineOwnerDownloads(
      loop.connection,
      reloadCatalog: (_) async {},
    );
    await facade.refresh();
    expect(facade.connectionState, OfflineConnectionState.ready);
    expect(
      facade.entries.map((entry) => entry.id),
      original.map((entry) => entry.id),
    );
    expect(
      facade.entries.map((entry) => entry.track.lyrics),
      original.map((entry) => entry.track.lyrics),
    );
    expect(loop.transport.maximumResultChunks, greaterThan(300));
    expect(
      loop.transport.maximumResultChunks,
      lessThanOrEqualTo(OwnerWire.maximumChunks),
    );
  });

  test('production UI command IDs keep working beyond the duplicate window and reject retired replay', () async {
    final downloads = _Downloads()..rows = [_entry('a')];
    final endpoint = OfflineOwnerEndpoint(
      downloads: downloads,
      identity: () => _identity,
      catalogRevision: () async => 1,
    );
    final loop = _Loopback(endpoint);
    final facade = OfflineOwnerDownloads(
      loop.connection,
      reloadCatalog: (_) async {},
    );
    addTearDown(() async {
      await facade.detach();
      facade.dispose();
      await loop.close();
      await endpoint.close();
      downloads.dispose();
    });
    await facade.refresh();
    for (var index = 0; index < 600; index++) {
      await facade.pause('a');
    }
    expect(downloads.pauseCalls, 600);
    expect(facade.connectionState, OfflineConnectionState.ready);
    expect(facade.entries.single.status, OfflineDownloadStatus.paused);
    expect(loop.commandIds, hasLength(600));
    expect(loop.commandIds.first, matches(RegExp(r'^[0-9a-f]{32}:1$')));
    final prefix = loop.commandIds.first.split(':').first;
    expect(
      loop.commandIds,
      List.generate(600, (index) => '$prefix:${index + 1}'),
    );

    OfflineOwnerCommand pause(String id) => OfflineOwnerCommand(
      commandId: id,
      identity: _identity,
      operation: OfflineOwnerOperation.pause,
      entryId: 'a',
    );
    final latest = await loop.connection.execute(pause('$prefix:600'));
    final duplicate = await loop.connection.execute(pause('$prefix:600'));
    expect(duplicate.revision, latest.revision);
    expect(downloads.pauseCalls, 600);
    // The native adapter and typed endpoint have both retired this ID. A
    // delayed identical envelope must fail instead of executing it again.
    await expectLater(
      loop.connection.execute(pause('$prefix:1')),
      throwsA(isA<OwnerUnavailableException>()),
    );
    expect(downloads.pauseCalls, 600);
    await facade.pause('a');
    expect(downloads.pauseCalls, 601);
    expect(loop.commandIds.last, '$prefix:601');
    expect(facade.connectionState, OfflineConnectionState.ready);
  });

  test('pending serialized commands share duplicates and recover after request pressure drains', () async {
    // The client reserves two wire slots for authority-revoking requests.
    // Leave one ordinary slot for a duplicate of an accepted mutation.
    const uniqueCommands = OwnerWire.maximumRequests - 3;
    final downloads = _Downloads()
      ..pauseGate = Completer<void>()
      ..expectedPauseCalls = uniqueCommands;
    final endpoint = OfflineOwnerEndpoint(
      downloads: downloads,
      identity: () => _identity,
    );
    final loop = _Loopback(endpoint);
    addTearDown(() async {
      if (!downloads.pauseGate!.isCompleted) downloads.pauseGate!.complete();
      await loop.close();
      await endpoint.close();
      downloads.dispose();
    });
    await loop.client.initialize();
    OfflineOwnerCommand pause(int counter) => OfflineOwnerCommand(
      commandId: '0123456789abcdef0123456789abcdef:$counter',
      identity: _identity,
      operation: OfflineOwnerOperation.pause,
      entryId: 'a',
    );
    final pending = [
      for (var counter = 1; counter <= uniqueCommands; counter++)
        loop.connection.execute(pause(counter)),
    ];
    await downloads.allPausesStarted.future;
    final duplicate = loop.connection.execute(pause(1));
    await expectLater(
      loop.connection.execute(pause(uniqueCommands + 1)),
      throwsA(isA<OwnerUnavailableException>()),
    );
    expect(downloads.pauseCalls, uniqueCommands);
    expect(downloads.pauseCompleted, isFalse);
    expect(downloads.cancelCalls, 0);
    downloads.pauseGate!.complete();
    final receipts = await Future.wait([...pending, duplicate]);
    expect(receipts.last.commandId, receipts.first.commandId);
    expect(receipts.last.revision, receipts.first.revision);
    expect(downloads.pauseCalls, uniqueCommands);
    final next = await loop.connection.execute(pause(uniqueCommands + 1));
    expect(next.commandId, endsWith(':${uniqueCommands + 1}'));
    expect(downloads.pauseCalls, uniqueCommands + 1);
    expect(downloads.cancelCalls, 0);
  });

  test('same serialized command reuses typed object while changed payload is rejected', () async {
    final downloads = _Downloads();
    final endpoint = OfflineOwnerEndpoint(
      downloads: downloads,
      identity: () => _identity,
      catalogRevision: () async => 1,
    );
    final loop = _Loopback(endpoint);
    addTearDown(() async {
      await loop.close();
      await endpoint.close();
      downloads.dispose();
    });
    final command = OfflineOwnerCommand(
      commandId: 'rpc:1',
      identity: _identity,
      operation: OfflineOwnerOperation.pause,
      entryId: 'a',
    );
    final first = await loop.connection.execute(command);
    // The decoder constructs a new instance on each request; the adapter must
    // canonicalize it before handing it to the typed endpoint's duplicate fence.
    final second = await loop.connection.execute(
      OfflineOwnerCommand(
        commandId: 'rpc:1',
        identity: _identity,
        operation: OfflineOwnerOperation.pause,
        entryId: 'a',
      ),
    );
    expect(first.commandId, second.commandId);
    expect(first.revision, second.revision);
    expect(downloads.pauseCalls, 1);
    await expectLater(
      loop.connection.execute(
        OfflineOwnerCommand(
          commandId: 'rpc:1',
          identity: _identity,
          operation: OfflineOwnerOperation.pause,
          entryId: 'different',
        ),
      ),
      throwsA(isA<OwnerUnavailableException>()),
    );
    expect(downloads.pauseCalls, 1);
  });

  test(
    'UI close drains an accepted mutation without turning it into cancel',
    () async {
      final downloads = _Downloads()..pauseGate = Completer<void>();
      final endpoint = OfflineOwnerEndpoint(
        downloads: downloads,
        identity: () => _identity,
        catalogRevision: () async => 1,
      );
      final loop = _Loopback(endpoint);
      addTearDown(() async {
        await loop.close();
        await endpoint.close();
        downloads.dispose();
      });
      final operation = loop.connection.execute(
        OfflineOwnerCommand(
          commandId: 'rpc:1',
          identity: _identity,
          operation: OfflineOwnerOperation.pause,
          entryId: 'a',
        ),
      );
      final failedReply = expectLater(
        operation,
        throwsA(isA<OwnerUnavailableException>()),
      );
      await downloads.pauseStarted.future;
      var closed = false;
      final closing = loop.client.close().then((_) => closed = true);
      await Future<void>.delayed(Duration.zero);
      expect(closed, isFalse);
      expect(downloads.cancelCalls, 0);
      downloads.pauseGate!.complete();
      await failedReply;
      await closing;
      expect(downloads.pauseCompleted, isTrue);
      expect(downloads.pauseCalls, 1);
      expect(downloads.cancelCalls, 0);
      expect(downloads.closeCalls, 0);
    },
  );

  test(
    'lost mutating ACK keeps old projection until explicit read without replay',
    () async {
      final downloads = _Downloads()..rows = [_entry('a')];
      final endpoint = OfflineOwnerEndpoint(
        downloads: downloads,
        identity: () => _identity,
        catalogRevision: () async => 1,
      );
      final loop = _Loopback(endpoint);
      final facade = OfflineOwnerDownloads(
        loop.connection,
        reloadCatalog: (_) async {},
      );
      addTearDown(() async {
        await facade.detach();
        facade.dispose();
        await loop.close();
        await endpoint.close();
        downloads.dispose();
      });
      await facade.refresh();
      final confirmed = facade.entries;
      loop.transport.loseNextResult = true;
      await expectLater(
        facade.pause('a'),
        throwsA(isA<OfflineOwnerCommandUnconfirmedException>()),
      );
      expect(facade.connectionState, OfflineConnectionState.unavailable);
      expect(identical(facade.entries, confirmed), isTrue);
      expect(downloads.pauseCalls, 1);
      await facade.refresh();
      expect(facade.entries.single.status, OfflineDownloadStatus.paused);
      expect(downloads.pauseCalls, 1);
    },
  );
}

class _UiRepository extends TuneberthLibraryRepository {
  _UiRepository({required super.database, required Open115Gateway gateway})
    : super(
        cloudGateway: gateway,
        localScanner: LocalLibraryScanner(
          metadataReader: LocalMetadataReader(),
        ),
      );
  int offlineWrites = 0;
  @override
  Future<void> syncOfflineTracks(List<MusicTrack> tracks) async {
    offlineWrites++;
    throw StateError('UI must only reload the owner catalog');
  }
}

class _Loopback {
  _Loopback(OfflineOwnerEndpoint endpoint) {
    handler = OwnerDownloadsHandler(
      endpoint: endpoint,
      emit: (connectionId, event) =>
          server.emit(event, connectionId: connectionId),
    );
    server = OwnerWireServer(
      bootId: _identity.bootId,
      dispatch: (operation, payload, context) {
        operations.add(operation);
        if (operation == 'downloads.execute') {
          commandIds.add(payload['commandId']! as String);
        }
        transport.operationsByRequest[context.requestId] = operation;
        return handler.handle(operation, payload, context);
      },
      sendEvent: (_, frame) => transport.eventController.add(frame),
    );
    transport = _Transport(server, handler);
    client = OwnerClient(transport: transport);
    connection = NativeOfflineOwnerConnection(client);
  }
  late final OwnerDownloadsHandler handler;
  late final OwnerWireServer server;
  late final _Transport transport;
  late final OwnerClient client;
  late final NativeOfflineOwnerConnection connection;
  final operations = <String>[];
  final commandIds = <String>[];
  bool _closed = false;
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await connection.detach();
    await client.close();
    await server.close();
    await handler.close();
    await transport.close();
  }
}

class _Transport implements OwnerTransport {
  _Transport(this.server, this.handler);
  final OwnerWireServer server;
  final OwnerDownloadsHandler handler;
  final eventController = StreamController<String>.broadcast(sync: true);
  final disconnectController = StreamController<void>.broadcast(sync: true);
  String? _connectionId;
  int _connectionCount = 0;
  int maximumRequestChunks = 0;
  int maximumResultChunks = 0;
  final operationsByRequest = <int, String>{};
  bool unavailable = false;
  bool loseNextResult = false;
  @override
  Stream<String> get events => eventController.stream;
  @override
  Stream<void> get disconnects => disconnectController.stream;
  @override
  Future<OwnerHandshake> attach() async {
    if (unavailable) throw PlatformException(code: 'disconnected');
    return OwnerHandshake(
      bootId: _identity.bootId,
      connectionId: _connectionId ??= 'lease:${++_connectionCount}',
      filesPath: '/fixture/files',
      cachePath: '/fixture/cache',
    );
  }

  @override
  Future<String> exchange(String raw) async {
    if (unavailable) throw PlatformException(code: 'disconnected');
    expect(
      utf8.encode(raw).length,
      lessThanOrEqualTo(OwnerWire.maximumFrameBytes),
    );
    final request = OwnerWire.decodeFrame(raw);
    final count = request['count']! as int;
    if (request['kind'] == 'request' && count > maximumRequestChunks) {
      maximumRequestChunks = count;
    }
    final result = await server.exchange(
      request['connectionId']! as String,
      raw,
    );
    expect(
      utf8.encode(result).length,
      lessThanOrEqualTo(OwnerWire.maximumFrameBytes),
    );
    final decoded = OwnerWire.decodeFrame(result);
    if (decoded['kind'] == 'result') {
      final chunks = decoded['count']! as int;
      if (chunks > maximumResultChunks) maximumResultChunks = chunks;
      if (loseNextResult &&
          operationsByRequest[decoded['requestId']] == 'downloads.execute') {
        loseNextResult = false;
        throw PlatformException(code: 'lost-ack');
      }
    }
    return result;
  }

  @override
  Future<void> detach() async {
    final id = _connectionId;
    _connectionId = null;
    if (id == null) return;
    await server.detach(id);
    await handler.detach(id);
  }

  Future<void> close() async {
    await detach();
    await eventController.close();
    await disconnectController.close();
  }
}

OfflineDownload _entry(String id, {String lyrics = ''}) => OfflineDownload(
  id: id,
  accountId: _identity.accountId!,
  authorizationGeneration: _identity.authorizationGeneration,
  track: _cloud.copyWith(id: '115:$id', sourceId: id, lyrics: lyrics),
  status: OfflineDownloadStatus.queued,
  filePath: '/fixture/$id.flac',
);

class _Downloads extends ChangeNotifier implements OfflineDownloads {
  List<OfflineDownload> rows = [];
  int pauseCalls = 0;
  int cancelCalls = 0;
  int closeCalls = 0;
  bool pauseCompleted = false;
  Completer<void>? pauseGate;
  final pauseStarted = Completer<void>();
  int? expectedPauseCalls;
  final allPausesStarted = Completer<void>();
  void replaceRows(List<OfflineDownload> value) {
    rows = value;
    notifyListeners();
  }

  @override
  OfflineConnectionState get connectionState => OfflineConnectionState.ready;
  @override
  String? get errorMessage => null;
  @override
  List<OfflineDownload> get entries => List.unmodifiable(rows);
  @override
  int? get storageQuotaBytes => null;
  @override
  int get storageCommittedBytes => 0;
  @override
  Future<void> pause(String id) async {
    pauseCalls++;
    if (!pauseStarted.isCompleted) pauseStarted.complete();
    if (pauseCalls == expectedPauseCalls && !allPausesStarted.isCompleted) {
      allPausesStarted.complete();
    }
    if (pauseGate != null) await pauseGate!.future;
    rows = [
      for (final row in rows)
        row.id == id ? row.copyWith(status: OfflineDownloadStatus.paused) : row,
    ];
    pauseCompleted = true;
    notifyListeners();
  }

  @override
  Future<void> cancel(String id) async => cancelCalls++;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
