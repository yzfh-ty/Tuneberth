import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
// Exercises acknowledged writes on the application's existing store adapter.
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:tuneberth/core/auth/auth_session.dart';
import 'package:tuneberth/core/auth/token_store.dart';
import 'package:tuneberth/core/backup/backup_archive.dart';
import 'package:tuneberth/core/lifecycle/runtime_graph_lifecycle.dart';
import 'package:tuneberth/core/network/cloud115_gateway.dart';
import 'package:tuneberth/core/network/open115_client.dart';
import 'package:tuneberth/core/storage/app_preferences.dart';
import 'package:tuneberth/core/storage/music_database.dart';
import 'package:tuneberth/features/library/data/local_library_scanner.dart';
import 'package:tuneberth/features/library/data/local_metadata_reader.dart';
import 'package:tuneberth/features/library/data/tuneberth_library_repository.dart';
import 'package:tuneberth/features/library/domain/library_catalog_snapshot.dart';
import 'package:tuneberth/features/library/domain/library_merge.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/library/presentation/library_controller.dart';

const _local = MusicTrack(
  id: 'local:prepared',
  sourceId: 'prepared',
  sourceType: MusicSourceType.local,
  title: 'Prepared local',
  filePath: '/library/prepared.flac',
  extension: 'flac',
);
const _cloud = MusicTrack(
  id: '115:prepared',
  sourceId: 'prepared',
  sourceType: MusicSourceType.cloud115,
  title: 'Prepared cloud',
  extension: 'flac',
);

final class _Store extends InMemorySharedPreferencesStore {
  _Store() : super.empty();

  final writes = <String>[];
  bool rejectRoots = false;
  bool commitRootsThenThrow = false;
  bool acknowledgeRootsWithoutWrite = false;

  @override
  Future<bool> setValue(String valueType, String key, Object value) async {
    writes.add(key);
    if (key.endsWith('tuneberth.local.folders')) {
      if (rejectRoots) return false;
      if (acknowledgeRootsWithoutWrite) return true;
      final saved = await super.setValue(valueType, key, value);
      if (commitRootsThenThrow) throw StateError('Root mirror ACK lost');
      return saved;
    }
    return super.setValue(valueType, key, value);
  }
}

final class _Account extends AuthSession {
  _Account(Open115Client client)
    : super(client: client, tokenStore: InMemoryTokenStore());

  bool connected = false;

  @override
  bool get isConnected => connected;

  void emitConnected() {
    connected = true;
    notifyListeners();
  }
}

final class _Gateway implements Cloud115Gateway {
  final registered = <String>[];

  @override
  void registerKnownTrack(MusicTrack track) => registered.add(track.id);

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Unexpected cloud call: ${invocation.memberName}');
}

final class _Repository extends TuneberthLibraryRepository {
  _Repository({required super.database, required _Gateway gateway})
    : super(
        cloudGateway: gateway,
        localScanner: LocalLibraryScanner(
          metadataReader: LocalMetadataReader(),
        ),
      );

  final calls = <String>[];

  @override
  Future<List<String>> initializeLocalSources(List<String> fallbackRoots) {
    calls.add('initializeLocalSources');
    return super.initializeLocalSources(fallbackRoots);
  }

  @override
  Future<LibraryCatalogSnapshot> loadCatalogSnapshot() {
    calls.add('loadCatalogSnapshot');
    return super.loadCatalogSnapshot();
  }

  @override
  Future<int> enrichCloudMetadata({
    void Function(int completed, int total)? onProgress,
    void Function(MusicTrack updated)? onTrackUpdated,
    bool Function()? isCancelled,
  }) async {
    calls.add('enrichCloudMetadata');
    return 0;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late SharedPreferencesStorePlatform previousStore;
  late _Store store;
  late AppPreferences preferences;
  late MusicDatabase database;
  late Open115Client client;
  late _Account account;
  late _Gateway gateway;
  late _Repository repository;
  late RuntimeGraphLifecycle lifecycle;
  late LibraryController controller;

  setUp(() async {
    previousStore = SharedPreferencesStorePlatform.instance;
    SharedPreferences.setMockInitialValues({});
    store = _Store();
    SharedPreferencesStorePlatform.instance = store;
    preferences = await AppPreferences.load();
    await preferences.setLocalFolders(['/legacy-preference-root']);
    store.writes.clear();
    database = await MusicDatabase.openInMemory();
    await database.upsertTracks([_local, _cloud]);
    await database.setFavorites([_cloud.id], true);
    final playlistId = await database.createPlaylistWithTracks(
      'Prepared collection',
      [_cloud.id, _local.id],
    );
    expect(playlistId, greaterThan(0));
    client = Open115Client();
    account = _Account(client);
    gateway = _Gateway();
    repository = _Repository(database: database, gateway: gateway);
    lifecycle = RuntimeGraphLifecycle.preparing();
    controller = LibraryController(
      authSession: account,
      repository: repository,
      preferences: preferences,
      lifecycle: lifecycle,
    );
  });

  tearDown(() async {
    await controller.close();
    account.dispose();
    client.dispose();
    await database.close();
    SharedPreferencesStorePlatform.instance = previousStore;
  });

  Future<Uint8List> bytes() async => const BackupArchiveCodec().encode(
    BackupArchive(
      sourceLibraryId: '00000000000000000000000000000001',
      createdAtMillis: 1,
      database: await database.getBackupSnapshot(),
      preferences: await preferences.exportSnapshot(),
    ),
  );

  Future<void> hydrate() async => controller.hydratePreparedSnapshot(
    catalog: await database.getCatalogSnapshot(),
    local: await database.getLocalLibrarySnapshot(),
  );

  void activate() {
    lifecycle.markPrepared();
    lifecycle.beginActivation();
    lifecycle.activate();
  }

  test(
    'pure hydration keeps committed catalog, roots and preferences intact',
    () async {
      await database.setLocalSources(['/authoritative-root']);
      final before = await bytes();
      final catalog = await database.getCatalogSnapshot();
      await hydrate();

      expect(controller.rawTracks.map((track) => track.id), [
        _local.id,
        _cloud.id,
      ]);
      expect(controller.favoriteIds, {_cloud.id});
      expect(controller.playlists.single.trackIds, [_cloud.id, _local.id]);
      expect(controller.favoriteTracks.single.id, _cloud.id);
      expect(controller.catalogRevision, catalog.revision);
      expect(controller.localFolders, ['/authoritative-root']);
      expect(preferences.localFolders, ['/legacy-preference-root']);
      expect(repository.calls, isEmpty);
      expect(gateway.registered, isEmpty);
      expect(store.writes, isEmpty);

      await controller.close();
      expect(await bytes(), orderedEquals(before));
      expect(store.writes, isEmpty);
    },
  );

  test(
    'legacy null roots remain uninitialized until explicit activation',
    () async {
      final before = await bytes();
      expect((await database.getLocalLibrarySnapshot()).roots, isNull);
      await hydrate();
      expect(controller.localFolders, ['/legacy-preference-root']);
      expect((await database.getLocalLibrarySnapshot()).roots, isNull);
      expect(await bytes(), orderedEquals(before));
      expect(repository.calls, isEmpty);
      expect(store.writes, isEmpty);

      activate();
      await controller.initialize();
      expect((await database.getLocalLibrarySnapshot()).roots, [
        '/legacy-preference-root',
      ]);
      expect(repository.calls, [
        'initializeLocalSources',
        'loadCatalogSnapshot',
      ]);
      expect(gateway.registered, [_cloud.id]);
    },
  );

  test('initialized empty roots do not adopt stale preference roots', () async {
    await database.setLocalSources([]);
    final before = await bytes();
    await hydrate();
    expect(controller.localFolders, isEmpty);
    expect(preferences.localFolders, ['/legacy-preference-root']);
    expect(await bytes(), orderedEquals(before));

    activate();
    await controller.initialize();
    expect(preferences.localFolders, isEmpty);
    expect((await database.getLocalLibrarySnapshot()).roots, isEmpty);
    expect(store.writes, hasLength(1));
  });

  test(
    'prepared public commands reject before projections or writers change',
    () async {
      await hydrate();
      final before = await bytes();
      final folders = controller.localFolders;
      final tracksRevision = controller.tracksRevision;
      final favoritesRevision = controller.favoritesRevision;
      final commands = <void Function()>[
        () => controller.initialize(),
        () => controller.restoreLocalSources(),
        () => controller.reloadCatalog(minimumRevision: 0),
        () => controller.setSearchQuery('changed'),
        () => controller.setSourceFilter(LibrarySourceFilter.local),
        () => controller.setSortOrder(LibrarySortOrder.artist),
        controller.cancelScan,
        () => controller.setCloudRoot(cid: '42', name: 'Changed'),
        controller.syncCloud,
        controller.clearCloudData,
        controller.enrichCloudMetadata,
        () => controller.importLocalFiles(['/should-not-open.flac']),
        () => controller.importLocalTracks([_local]),
        () => controller.removeImportedLocalTracks([_local.id]),
        () => controller.relocateLocalFolder(
          '/old',
          '/new',
          runWithPlayback: (_, _) async {},
        ),
        () => controller.addLocalFolder('/new'),
        () => controller.removeLocalFolder('/legacy-preference-root'),
        controller.syncLocal,
        controller.syncAll,
        () => controller.syncOfflineTracks([]),
        () => controller.toggleFavorite(_local.id),
        () => controller.setFavorites([_local.id], true),
        () => controller.createPlaylist('Should not create'),
        () => controller.renamePlaylist(1, 'Should not rename'),
        () => controller.createPlaylistWithTracks('New', [_local.id]),
        () => controller.setPlaylistTrackOrder(1, [_local.id, _cloud.id]),
        () => controller.movePlaylistTrack(1, 0, 1),
        () => controller.deletePlaylist(1),
        () => controller.addTrackToPlaylist(1, _local.id),
        () => controller.removeTrackFromPlaylist(1, _cloud.id),
        () => controller.seedTracksForTesting([]),
      ];
      for (final command in commands) {
        expect(command, throwsStateError);
      }
      expect(await bytes(), orderedEquals(before));
      expect(controller.localFolders, folders);
      expect(controller.tracksRevision, tracksRevision);
      expect(controller.favoritesRevision, favoritesRevision);
      expect(controller.searchQuery, isEmpty);
      expect(controller.isBusyWithLocalFiles, isFalse);
      expect(repository.calls, isEmpty);
      expect(gateway.registered, isEmpty);
      expect(store.writes, isEmpty);
    },
  );

  test('account notifications cannot start prepared cloud work', () async {
    await hydrate();
    final before = await bytes();
    account.emitConnected();
    await Future<void>.delayed(Duration.zero);
    expect(controller.isEnrichingCloudMetadata, isFalse);
    expect(repository.calls, isEmpty);
    expect(gateway.registered, isEmpty);
    expect(await bytes(), orderedEquals(before));
    await controller.close();
    account.emitConnected();
    expect(repository.calls, isEmpty);
    expect(store.writes, isEmpty);
  });

  test(
    'hydration is single-use and unavailable after activation or close',
    () async {
      final catalog = await database.getCatalogSnapshot();
      final local = await database.getLocalLibrarySnapshot();
      controller.hydratePreparedSnapshot(catalog: catalog, local: local);
      expect(
        () =>
            controller.hydratePreparedSnapshot(catalog: catalog, local: local),
        throwsStateError,
      );
      activate();
      expect(
        () =>
            controller.hydratePreparedSnapshot(catalog: catalog, local: local),
        throwsStateError,
      );
      await controller.close();
      expect(
        () =>
            controller.hydratePreparedSnapshot(catalog: catalog, local: local),
        throwsStateError,
      );
    },
  );

  test('invalid revisions reject the entire prepared projection', () async {
    final local = await database.getLocalLibrarySnapshot();
    expect(
      () => controller.hydratePreparedSnapshot(
        catalog: LibraryCatalogSnapshot(
          revision: -1,
          tracks: [_cloud],
          favoriteIds: [],
          playlists: [],
        ),
        local: local,
      ),
      throwsStateError,
    );
    expect(controller.rawTracks, isEmpty);
    await hydrate();
    expect(controller.rawTracks, hasLength(2));
  });

  test('strict activation confirms authoritative roots and latest pure catalog while public admission stays closed', () async {
    await database.setLocalSources(['/authoritative-root']);
    await hydrate();
    lifecycle.markPrepared();
    lifecycle.beginActivation();
    await database.upsertTracks([_local.copyWith(title: 'Latest metadata')]);
    account.emitConnected();
    await controller.initializeForActivation(
      readCatalog: database.getCatalogSnapshot,
    );
    expect(controller.localFolders, ['/authoritative-root']);
    expect(preferences.localFolders, ['/authoritative-root']);
    expect(controller.rawTracks.first.title, 'Latest metadata');
    expect(controller.catalogRevision, await database.getCatalogRevision());
    expect(repository.calls, ['initializeLocalSources']);
    expect(gateway.registered, isEmpty);
    expect(controller.isEnrichingCloudMetadata, isFalse);
    expect(() => controller.initialize(), throwsStateError);
    expect(
      () => controller.reloadCatalog(minimumRevision: 0),
      throwsStateError,
    );
    expect(() => controller.toggleFavorite(_local.id), throwsStateError);
    expect(() => controller.setSearchQuery('forbidden'), throwsStateError);
    lifecycle.activate();
    await controller.initialize();
    expect(repository.calls, ['initializeLocalSources']);
  });

  test('activation initialization shares its full Future and confirms an uninitialized root once', () async {
    await hydrate();
    lifecycle.markPrepared();
    lifecycle.beginActivation();
    final entered = Completer<void>();
    final release = Completer<void>();
    final first = controller.initializeForActivation(
      readCatalog: () async {
        entered.complete();
        await release.future;
        return database.getCatalogSnapshot();
      },
    );
    final second = controller.initializeForActivation(
      readCatalog: () => throw StateError('Second reader must not run'),
    );
    expect(second, same(first));
    await entered.future;
    expect(controller.isLoading, isTrue);
    expect((await database.getLocalLibrarySnapshot()).roots, [
      '/legacy-preference-root',
    ]);
    release.complete();
    await first;
    expect(controller.isLoading, isFalse);
    expect(repository.calls, ['initializeLocalSources']);
  });

  test('failed roots mirror confirmation propagates and the same candidate retries without ordinary bootstrap', () async {
    await database.setLocalSources([]);
    await hydrate();
    lifecycle.markPrepared();
    lifecycle.beginActivation();
    store.rejectRoots = true;
    await expectLater(
      controller.initializeForActivation(
        readCatalog: database.getCatalogSnapshot,
      ),
      throwsStateError,
    );
    expect(preferences.localFolders, ['/legacy-preference-root']);
    expect(controller.isLoading, isFalse);
    expect(gateway.registered, isEmpty);
    store.rejectRoots = false;
    await controller.initializeForActivation(
      readCatalog: database.getCatalogSnapshot,
    );
    expect(preferences.localFolders, isEmpty);
    expect(controller.localFolders, isEmpty);
    expect(repository.calls, [
      'initializeLocalSources',
      'initializeLocalSources',
    ]);
    expect(gateway.registered, isEmpty);
  });

  test('strict catalog reads propagate failure and reject an unconfirmed minimum without replacing the projection', () async {
    await hydrate();
    lifecycle.markPrepared();
    lifecycle.beginActivation();
    final revision = controller.catalogRevision;
    await expectLater(
      controller.reloadCatalogForActivation(
        minimumRevision: revision,
        readCatalog: () => Future.error(StateError('Read unavailable')),
      ),
      throwsStateError,
    );
    await expectLater(
      controller.reloadCatalogForActivation(
        minimumRevision: revision + 1,
        readCatalog: database.getCatalogSnapshot,
      ),
      throwsA(isA<LibraryCatalogUnavailableException>()),
    );
    expect(controller.catalogRevision, revision);
    await database.upsertTracks([_local.copyWith(title: 'Confirmed')]);
    await controller.reloadCatalogForActivation(
      minimumRevision: revision + 1,
      readCatalog: database.getCatalogSnapshot,
    );
    expect(controller.rawTracks.first.title, 'Confirmed');
    expect(repository.calls, isEmpty);
    expect(gateway.registered, isEmpty);
  });

  for (final committed in [true, false]) {
    test(
      'strict root mirror requires durable readback and retries uncertain ACK ($committed) without replaying a confirmed assignment',
      () async {
        await database.setLocalSources([]);
        await hydrate();
        lifecycle.markPrepared();
        lifecycle.beginActivation();
        store
          ..commitRootsThenThrow = committed
          ..acknowledgeRootsWithoutWrite = !committed;
        await expectLater(
          controller.initializeForActivation(
            readCatalog: database.getCatalogSnapshot,
          ),
          throwsStateError,
        );
        expect(
          preferences.localFolders,
          committed ? isEmpty : ['/legacy-preference-root'],
        );
        final attempts = store.writes.length;
        store
          ..commitRootsThenThrow = false
          ..acknowledgeRootsWithoutWrite = false;
        await controller.initializeForActivation(
          readCatalog: database.getCatalogSnapshot,
        );
        expect(preferences.localFolders, isEmpty);
        expect(controller.localFolders, isEmpty);
        expect(store.writes.length, attempts + (committed ? 0 : 1));
        expect(gateway.registered, isEmpty);
      },
    );
  }

  test('activation-only APIs reject before hydration, after publication and after close', () async {
    void rejects() {
      expect(
        () => controller.initializeForActivation(
          readCatalog: database.getCatalogSnapshot,
        ),
        throwsStateError,
      );
      expect(
        () => controller.reloadCatalogForActivation(
          minimumRevision: 0,
          readCatalog: database.getCatalogSnapshot,
        ),
        throwsStateError,
      );
    }

    rejects();
    await hydrate();
    rejects();
    activate();
    rejects();
    await controller.close();
    rejects();
    expect(repository.calls, isEmpty);
    expect(store.writes, isEmpty);
  });

  test('close waits the exact activation read and prevents its late projection install', () async {
    await hydrate();
    lifecycle.markPrepared();
    lifecycle.beginActivation();
    final entered = Completer<void>();
    final release = Completer<void>();
    final revision = controller.catalogRevision;
    final initializing = controller.initializeForActivation(
      readCatalog: () async {
        entered.complete();
        await release.future;
        return database.getCatalogSnapshot();
      },
    );
    final failed = expectLater(initializing, throwsStateError);
    await entered.future;
    var closed = false;
    final closing = controller.close().then((_) => closed = true);
    await Future<void>.delayed(Duration.zero);
    expect(closed, isFalse);
    release.complete();
    await failed;
    await closing;
    expect(controller.catalogRevision, revision);
    expect(gateway.registered, isEmpty);
  });
}
