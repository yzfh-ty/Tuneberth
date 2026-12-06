import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
// Real app preference writes with controlled platform acknowledgements.
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:tuneberth/core/auth/auth_session.dart';
import 'package:tuneberth/core/auth/token_store.dart';
import 'package:tuneberth/core/lifecycle/runtime_graph_lifecycle.dart';
import 'package:tuneberth/core/network/open115_client.dart';
import 'package:tuneberth/core/network/open115_gateway.dart';
import 'package:tuneberth/core/storage/app_preferences.dart';
import 'package:tuneberth/core/storage/music_database.dart';
import 'package:tuneberth/features/library/data/local_audio_file_import.dart';
import 'package:tuneberth/features/library/data/local_library_scanner.dart';
import 'package:tuneberth/features/library/data/local_metadata_reader.dart';
import 'package:tuneberth/features/library/data/tuneberth_library_repository.dart';
import 'package:tuneberth/features/library/domain/library_merge.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/library/presentation/library_controller.dart';

const _document = MusicTrack(
  id: 'local:saf:retirement',
  sourceId: 'standalone:local:saf:retirement',
  sourceType: MusicSourceType.local,
  title: 'Accepted document',
  fileName: 'retirement.flac',
  extension: 'flac',
  filePath: 'content://fixture/document/retirement',
  metadataLoaded: true,
);

final class _Gate {
  _Gate() {
    addTearDown(open);
  }

  final entered = Completer<void>();
  final _release = Completer<void>();

  Future<void> hold() {
    if (!entered.isCompleted) entered.complete();
    return _release.future;
  }

  void open() {
    if (!_release.isCompleted) _release.complete();
  }
}

final class _Store extends InMemorySharedPreferencesStore {
  _Store() : super.empty();

  final folders = _Gate();
  final cid = _Gate();
  final name = _Gate();
  final writes = <String>[];
  bool holdFolders = false;
  bool holdRoot = false;

  @override
  Future<bool> setValue(String valueType, String key, Object value) async {
    writes.add(key);
    if (holdFolders && key.endsWith('tuneberth.local.folders')) {
      await folders.hold();
    }
    if (holdRoot && key.endsWith('tuneberth.open115.root_cid')) {
      await cid.hold();
    }
    if (holdRoot && key.endsWith('tuneberth.open115.root_name')) {
      await name.hold();
    }
    return super.setValue(valueType, key, value);
  }

  void open() {
    folders.open();
    cid.open();
    name.open();
  }
}

final class _Account extends AuthSession {
  _Account(Open115Client client)
    : super(client: client, tokenStore: InMemoryTokenStore());

  @override
  bool get isConnected => true;

  void emit() => notifyListeners();
}

final class _Repository extends TuneberthLibraryRepository {
  _Repository({required this.database, required Open115Gateway gateway})
    : super(
        database: database,
        cloudGateway: gateway,
        localScanner: LocalLibraryScanner(
          metadataReader: LocalMetadataReader(),
        ),
      );

  final MusicDatabase database;
  final roots = _Gate();
  final imported = _Gate();
  final favorite = _Gate();
  final localScan = _Gate();
  bool holdRoots = false;
  bool holdImportAck = false;
  bool holdFavoriteAck = false;
  bool failFavoriteAck = false;
  int rootCalls = 0;
  int importCalls = 0;
  int favoriteCalls = 0;
  int localCalls = 0;
  int cloudCalls = 0;
  int metadataCalls = 0;

  @override
  Future<List<String>> initializeLocalSources(
    List<String> fallbackRoots,
  ) async {
    rootCalls++;
    if (holdRoots) await roots.hold();
    return super.initializeLocalSources(fallbackRoots);
  }

  @override
  Future<LocalAudioImportResult> importLocalTracks(
    Iterable<MusicTrack> tracks, {
    bool Function()? isCancelled,
  }) async {
    importCalls++;
    final result = await super.importLocalTracks(
      tracks,
      isCancelled: isCancelled,
    );
    // The real SQLite commit precedes this deliberately delayed response.
    // Retirement must own both that response and the projection afterward.
    if (holdImportAck) await imported.hold();
    return result;
  }

  @override
  Future<void> setFavorites(Iterable<String> ids, bool favorite) async {
    favoriteCalls++;
    await super.setFavorites(ids, favorite);
    if (holdFavoriteAck) await this.favorite.hold();
    if (failFavoriteAck) throw StateError('Unconfirmed committed favorite');
  }

  @override
  Future<List<MusicTrack>> syncLocalFolders(
    List<String> folders, {
    void Function(int scannedFiles, int foundTracks)? onProgress,
    bool Function()? isCancelled,
  }) async {
    localCalls++;
    // Represents an already accepted repository response, after its real
    // database mutation. Cancellation cannot replace awaiting its final ACK.
    await database.upsertTracks([_document]);
    await localScan.hold();
    return [_document];
  }

  @override
  Future<List<MusicTrack>> syncCloudDirectory(
    String directoryId, {
    void Function(int scannedFolders, int foundTracks)? onProgress,
    bool Function()? isCancelled,
  }) async {
    cloudCalls++;
    return const [];
  }

  @override
  Future<int> enrichCloudMetadata({
    void Function(int completed, int total)? onProgress,
    void Function(MusicTrack updated)? onTrackUpdated,
    bool Function()? isCancelled,
  }) async {
    metadataCalls++;
    return 0;
  }

  void open() {
    for (final gate in [roots, imported, favorite, localScan]) {
      gate.open();
    }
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
  late Open115Gateway gateway;
  late _Repository repository;
  late RuntimeGraphLifecycle lifecycle;
  late LibraryController controller;

  setUp(() async {
    previousStore = SharedPreferencesStorePlatform.instance;
    SharedPreferences.setMockInitialValues({});
    store = _Store();
    SharedPreferencesStorePlatform.instance = store;
    preferences = await AppPreferences.load();
    database = await MusicDatabase.openInMemory();
    client = Open115Client();
    account = _Account(client);
    gateway = Open115Gateway(authSession: account, client: client);
    repository = _Repository(database: database, gateway: gateway);
    lifecycle = RuntimeGraphLifecycle.active();
    controller = LibraryController(
      authSession: account,
      repository: repository,
      preferences: preferences,
      lifecycle: lifecycle,
    );
  });

  tearDown(() async {
    repository.open();
    store.open();
    await controller.close();
    gateway.dispose();
    account.dispose();
    client.dispose();
    await database.close();
    SharedPreferencesStorePlatform.instance = previousStore;
  });

  void retire() {
    lifecycle.retire();
    controller.beginRetirement();
  }

  Future<void> turn() => Future<void>.delayed(Duration.zero);

  test('retirement closes every public writer synchronously', () async {
    controller.beginRetirement();
    controller.beginRetirement();
    for (final action in <void Function()>[
      () => controller.setSearchQuery('late'),
      () => controller.setSourceFilter(LibrarySourceFilter.local),
      () => controller.setSortOrder(LibrarySortOrder.artist),
      controller.cancelScan,
      () => controller.setCloudRoot(cid: 'late', name: 'Late'),
      controller.initialize,
      controller.restoreLocalSources,
      controller.syncAll,
      controller.syncLocal,
      controller.syncCloud,
      controller.enrichCloudMetadata,
      controller.clearCloudData,
      () => controller.syncOfflineTracks(const []),
      () => controller.reloadCatalog(minimumRevision: 0),
      () => controller.addLocalFolder('/late'),
      () => controller.removeLocalFolder('/late'),
      () => controller.importLocalFiles(['/late.flac']),
      () => controller.importLocalTracks([_document]),
      () => controller.removeImportedLocalTracks([_document.id]),
      () => controller.toggleFavorite(_document.id),
      () => controller.setFavorites([_document.id], true),
      () => controller.createPlaylist('late'),
      () => controller.createPlaylistWithTracks('late', [_document.id]),
      () => controller.renamePlaylist(1, 'late'),
      () => controller.deletePlaylist(1),
      () => controller.addTrackToPlaylist(1, _document.id),
      () => controller.removeTrackFromPlaylist(1, _document.id),
      () => controller.setPlaylistTrackOrder(1, [_document.id]),
      () => controller.movePlaylistTrack(1, 0, 1),
      () => controller.relocateLocalFolder(
        '/old',
        '/new',
        runWithPlayback: (_, _) async {},
      ),
      () => controller.seedTracksForTesting([_document]),
      () => controller.withAcceptedContinuation<void>((_) async {}),
    ]) {
      expect(action, throwsStateError);
    }
    account.emit();
    final drain = controller.drainForRetirement();
    expect(identical(drain, controller.drainForRetirement()), isTrue);
    await drain;
    expect(store.writes, isEmpty);
    expect(repository.rootCalls, 0);
    expect(repository.importCalls, 0);
    expect(repository.localCalls, 0);
    expect(repository.cloudCalls, 0);
    expect(repository.metadataCalls, 0);
    expect((await database.getLocalLibrarySnapshot()).roots, isNull);
    expect(controller.searchQuery, isEmpty);
  });

  test(
    'shared lifecycle rejects automatic work before local gate arrives',
    () async {
      lifecycle.retire();
      account.emit();
      expect(controller.initialize, throwsStateError);
      await controller.drainForRetirement();
      expect(repository.rootCalls, 0);
      expect(repository.metadataCalls, 0);
    },
  );

  test('accepted initialization keeps private bootstrap after reentrant retirement', () async {
    repository.holdRoots = true;
    Future<void>? draining;
    controller.addListener(() {
      if (controller.isLoading && draining == null) {
        retire();
        draining = controller.drainForRetirement();
      }
    });
    final initializing = controller.initialize();
    await repository.roots.entered.future;
    expect(draining, isNotNull);
    var drained = false;
    unawaited(draining!.then((_) => drained = true));
    await turn();
    expect(drained, isFalse);
    repository.roots.open();
    await initializing;
    await draining;
    expect((await database.getLocalLibrarySnapshot()).roots, isEmpty);
    expect(controller.errorMessage, isNull);
    expect(repository.rootCalls, 1);
    expect(repository.metadataCalls, 0);
  });

  test(
    'accepted folder save finishes preference ACK and DB tail after retirement',
    () async {
      store.holdFolders = true;
      final saving = controller.addLocalFolder('/accepted');
      retire();
      final drain = controller.drainForRetirement();
      var drained = false;
      unawaited(drain.then((_) => drained = true));
      await store.folders.entered.future;
      await turn();
      expect(drained, isFalse);
      expect((await database.getLocalLibrarySnapshot()).roots, isEmpty);
      store.folders.open();
      await saving;
      await drain;
      expect(preferences.localFolders, ['/accepted']);
      expect((await database.getLocalLibrarySnapshot()).roots, ['/accepted']);
      expect(repository.rootCalls, 1);
      expect(repository.localCalls, 0);
      expect(repository.metadataCalls, 0);
    },
  );

  test(
    'accepted document import drains real commit response and projection',
    () async {
      repository.holdImportAck = true;
      controller.addListener(() {
        if (controller.isImportingLocal) retire();
      });
      final importing = controller.importLocalTracks([_document]);
      await repository.imported.entered.future;
      expect(await database.getTrackById(_document.id), isNotNull);
      var drained = false;
      final drain = controller.drainForRetirement().then((_) => drained = true);
      await turn();
      expect(drained, isFalse);
      repository.imported.open();
      final result = await importing;
      await drain;
      expect(result.tracks.map((track) => track.id), [_document.id]);
      expect(controller.rawTracks.map((track) => track.id), [_document.id]);
      expect(repository.importCalls, 1);
      expect(repository.rootCalls, 1);
      expect(repository.metadataCalls, 0);
    },
  );

  test(
    'admitted pipeline retains explicit import authority across picker await',
    () async {
      final picker = _Gate();
      late LibraryContinuation saved;
      final importing = controller.withAcceptedContinuation((
        continuation,
      ) async {
        saved = continuation;
        await picker.hold();
        return continuation.importLocalTracks([_document]);
      });
      await picker.entered.future;
      retire();
      var drained = false;
      final drain = controller.drainForRetirement().then((_) => drained = true);
      await turn();
      expect(drained, isFalse);
      expect(repository.importCalls, 0);
      picker.open();
      final result = await importing;
      await drain;
      expect(result.tracks.map((track) => track.id), [_document.id]);
      expect(await database.getTrackById(_document.id), isNotNull);
      expect(repository.importCalls, 1);
      expect(repository.metadataCalls, 0);
      expect(() => saved.importLocalTracks([_document]), throwsStateError);
      expect(() => saved.importLocalFiles(['/late.flac']), throwsStateError);
      expect(
        () => saved.relocateLocalFolder(
          '/old',
          '/new',
          runWithPlayback: (_, _) async {},
        ),
        throwsStateError,
      );
    },
  );

  test('failed pipeline expires its authority without late writes', () async {
    late LibraryContinuation saved;
    final before = await database.getCatalogRevision();
    await expectLater(
      controller.withAcceptedContinuation<void>((continuation) async {
        saved = continuation;
        throw StateError('Picker failed before selection');
      }),
      throwsStateError,
    );
    expect(() => saved.importLocalTracks([_document]), throwsStateError);
    retire();
    await controller.drainForRetirement();
    expect(repository.importCalls, 0);
    expect(await database.getTrackById(_document.id), isNull);
    expect(await database.getCatalogRevision(), before);
  });

  test(
    'unawaited admitted child stays in drain after its handle expires',
    () async {
      repository.holdImportAck = true;
      late LibraryContinuation saved;
      late Future<LocalAudioImportResult> child;
      await controller.withAcceptedContinuation<void>((continuation) async {
        saved = continuation;
        child = continuation.importLocalTracks([_document]);
      });
      expect(() => saved.importLocalTracks([_document]), throwsStateError);
      retire();
      var drained = false;
      final drain = controller.drainForRetirement().then((_) => drained = true);
      await repository.imported.entered.future;
      await turn();
      expect(drained, isFalse);
      repository.imported.open();
      expect((await child).tracks.map((track) => track.id), [_document.id]);
      await drain;
      expect(repository.importCalls, 1);
    },
  );

  test(
    'queued collections preserve order without replay while retiring',
    () async {
      await database.upsertTracks([_document]);
      controller.seedTracksForTesting([_document]);
      final before = await database.getCatalogRevision();
      repository.holdFavoriteAck = true;
      final adding = controller.setFavorites([_document.id], true);
      final removing = controller.setFavorites([_document.id], false);
      await repository.favorite.entered.future;
      expect(await database.getFavoriteIds(), {_document.id});
      retire();
      var drained = false;
      final drain = controller.drainForRetirement().then((_) => drained = true);
      await turn();
      expect(drained, isFalse);
      repository.favorite.open();
      await Future.wait([adding, removing, drain]);
      expect(repository.favoriteCalls, 2);
      expect(await database.getFavoriteIds(), isEmpty);
      expect(await database.getCatalogRevision(), before + 2);
    },
  );

  test(
    'unconfirmed committed mutation settles drain and is never replayed',
    () async {
      await database.upsertTracks([_document]);
      controller.seedTracksForTesting([_document]);
      repository.holdFavoriteAck = true;
      repository.failFavoriteAck = true;
      final adding = controller.setFavorites([_document.id], true);
      final failure = expectLater(adding, throwsStateError);
      await repository.favorite.entered.future;
      final revision = await database.getCatalogRevision();
      retire();
      final drain = controller.drainForRetirement();
      repository.favorite.open();
      await failure;
      await drain;
      await controller.close();
      expect(repository.favoriteCalls, 1);
      expect(await database.getFavoriteIds(), {_document.id});
      expect(await database.getCatalogRevision(), revision);
    },
  );

  test('retirement owns both root preference ACKs', () async {
    store.holdRoot = true;
    final saving = controller.setCloudRoot(cid: 'accepted', name: 'Accepted');
    await store.cid.entered.future;
    retire();
    var drained = false;
    final drain = controller.drainForRetirement().then((_) => drained = true);
    store.cid.open();
    await store.name.entered.future;
    await turn();
    expect(drained, isFalse);
    store.name.open();
    await saving;
    await drain;
    expect(preferences.open115RootCid, 'accepted');
    expect(preferences.open115RootName, 'Accepted');
  });

  test(
    'syncAll drains accepted local ACK without starting a new cloud scan',
    () async {
      await preferences.setLocalFolders(['/accepted']);
      // The controller captured the constructor fallback; use its public source
      // change before the test so the same production scan path owns this call.
      final scanning = controller.addLocalFolder('/accepted');
      await repository.localScan.entered.future;
      final syncing = controller.syncAll();
      retire();
      account.emit();
      var drained = false;
      final drain = controller.drainForRetirement().then((_) => drained = true);
      await turn();
      expect(drained, isFalse);
      repository.localScan.open();
      await Future.wait([scanning, syncing, drain]);
      expect(await database.getTrackById(_document.id), isNotNull);
      expect(repository.localCalls, 1);
      expect(repository.cloudCalls, 0);
      expect(repository.metadataCalls, 0);
    },
  );
}
