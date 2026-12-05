import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
// Controlled acknowledgements for the app's existing preference dependency.
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:tuneberth/core/auth/auth_session.dart';
import 'package:tuneberth/core/auth/token_store.dart';
import 'package:tuneberth/core/network/open115_client.dart';
import 'package:tuneberth/core/network/open115_gateway.dart';
import 'package:tuneberth/core/storage/app_preferences.dart';
import 'package:tuneberth/core/storage/music_database.dart';
import 'package:tuneberth/features/library/data/local_library_scanner.dart';
import 'package:tuneberth/features/library/data/local_metadata_reader.dart';
import 'package:tuneberth/features/library/data/tuneberth_library_repository.dart';
import 'package:tuneberth/features/library/domain/library_catalog_snapshot.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/library/presentation/library_controller.dart';

const _cloud = MusicTrack(
  id: '115:drain',
  sourceId: 'drain',
  sourceType: MusicSourceType.cloud115,
  title: 'Cloud drain fixture',
);
const _offline = MusicTrack(
  id: 'offline:drain',
  sourceId: 'drain',
  sourceType: MusicSourceType.offline,
  title: 'Offline drain fixture',
  filePath: '/offline/drain.flac',
);

class _Gate {
  final entered = Completer<void>();
  final release = Completer<void>();

  Future<void> hold() {
    if (!entered.isCompleted) entered.complete();
    return release.future;
  }

  void open() {
    if (!release.isCompleted) release.complete();
  }
}

class _ConnectedAccount extends AuthSession {
  _ConnectedAccount(Open115Client client)
    : super(client: client, tokenStore: InMemoryTokenStore());

  @override
  bool get isConnected => true;
}

class _PreferenceStore extends InMemorySharedPreferencesStore {
  _PreferenceStore() : super.empty();

  final cid = _Gate();
  final name = _Gate();
  final writes = <String>[];
  bool gated = false;

  @override
  Future<bool> setValue(String valueType, String key, Object value) async {
    writes.add(key);
    if (gated && key.endsWith('tuneberth.open115.root_cid')) await cid.hold();
    if (gated && key.endsWith('tuneberth.open115.root_name')) await name.hold();
    return super.setValue(valueType, key, value);
  }

  void open() {
    cid.open();
    name.open();
  }
}

class _Repository extends TuneberthLibraryRepository {
  _Repository({required this.database, required Open115Gateway gateway})
    : super(
        database: database,
        cloudGateway: gateway,
        localScanner: LocalLibraryScanner(
          metadataReader: LocalMetadataReader(),
        ),
      );

  final MusicDatabase database;
  final cloud = _Gate();
  final clear = _Gate();
  final offline = _Gate();
  final metadata = _Gate();
  final favorite = _Gate();
  final favoriteWrites = <bool>[];
  int cloudCalls = 0;
  int clearCalls = 0;
  int offlineCalls = 0;
  int metadataCalls = 0;
  bool failClear = false;

  @override
  Future<List<MusicTrack>> syncCloudDirectory(
    String directoryId, {
    void Function(int scannedFolders, int foundTracks)? onProgress,
    bool Function()? isCancelled,
  }) async {
    cloudCalls++;
    // A repository callback accepted before shutdown can already own a DB
    // mutation. Cancellation does not stand in for awaiting its real result.
    await cloud.hold();
    await database.upsertTracks([_cloud]);
    return [_cloud];
  }

  @override
  Future<void> clearCloudTracks() async {
    clearCalls++;
    await clear.hold();
    if (failClear) throw StateError('Controlled mutation failure');
    await super.clearCloudTracks();
  }

  @override
  Future<void> syncOfflineTracks(List<MusicTrack> tracks) async {
    offlineCalls++;
    await offline.hold();
    await super.syncOfflineTracks(tracks);
  }

  @override
  Future<int> enrichCloudMetadata({
    void Function(int completed, int total)? onProgress,
    void Function(MusicTrack updated)? onTrackUpdated,
    bool Function()? isCancelled,
  }) async {
    metadataCalls++;
    await metadata.hold();
    return 0;
  }

  @override
  Future<void> setFavorites(Iterable<String> trackIds, bool favorite) async {
    favoriteWrites.add(favorite);
    await this.favorite.hold();
    await super.setFavorites(trackIds, favorite);
  }

  void open() {
    for (final gate in [cloud, clear, offline, metadata, favorite]) {
      gate.open();
    }
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late MusicDatabase database;
  late Open115Client client;
  late _ConnectedAccount account;
  late Open115Gateway gateway;
  late _Repository repository;
  late _PreferenceStore store;
  late AppPreferences preferences;
  late LibraryController controller;
  late SharedPreferencesStorePlatform previousStore;

  setUp(() async {
    previousStore = SharedPreferencesStorePlatform.instance;
    SharedPreferences.setMockInitialValues({});
    store = _PreferenceStore();
    SharedPreferencesStorePlatform.instance = store;
    preferences = await AppPreferences.load();
    database = await MusicDatabase.openInMemory();
    client = Open115Client();
    account = _ConnectedAccount(client);
    gateway = Open115Gateway(authSession: account, client: client);
    repository = _Repository(database: database, gateway: gateway);
    controller = LibraryController(
      authSession: account,
      repository: repository,
      preferences: preferences,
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

  Future<void> turn() => Future<void>.delayed(Duration.zero);

  test(
    'close waits for an accepted cloud mutation after cancellation',
    () async {
      final syncing = controller.syncCloud();
      await repository.cloud.entered.future;
      var closed = false;
      final closing = controller.close().then((_) => closed = true);
      await turn();
      expect(closed, isFalse);
      repository.cloud.open();
      await syncing;
      await closing;
      expect(await database.getTrackById(_cloud.id), isNotNull);
      expect(repository.metadataCalls, 0);
    },
  );

  test('close drains an accepted clear before storage can close', () async {
    await database.upsertTracks([_cloud]);
    final clearing = controller.clearCloudData();
    await repository.clear.entered.future;
    var closed = false;
    final closing = controller.close().then((_) => closed = true);
    await turn();
    expect(closed, isFalse);
    repository.clear.open();
    await clearing;
    await closing;
    expect(await database.getTrackById(_cloud.id), isNull);
  });

  test(
    'root save keeps both confirmed preference writes inside drain',
    () async {
      store.gated = true;
      final saving = controller.setCloudRoot(cid: 'folder', name: 'Saved root');
      await store.cid.entered.future;
      var closed = false;
      final closing = controller.close().then((_) => closed = true);
      await turn();
      expect(closed, isFalse);
      store.cid.open();
      await store.name.entered.future;
      await turn();
      expect(closed, isFalse);
      store.name.open();
      await saving;
      await closing;
      expect(preferences.open115RootCid, 'folder');
      expect(preferences.open115RootName, 'Saved root');
    },
  );

  test(
    'close sees metadata lease before synchronous status notification',
    () async {
      Future<void>? closing;
      controller.addListener(() {
        if (controller.isEnrichingCloudMetadata) closing ??= controller.close();
      });
      final enriching = controller.enrichCloudMetadata();
      await repository.metadata.entered.future;
      expect(closing, isNotNull);
      var closed = false;
      final observed = closing!.then((_) => closed = true);
      await turn();
      expect(closed, isFalse);
      repository.metadata.open();
      await enriching;
      await observed;
    },
  );

  test(
    'close sees cloud lease before synchronous status notification',
    () async {
      Future<void>? closing;
      controller.addListener(() {
        if (controller.isScanningCloud) closing ??= controller.close();
      });
      final syncing = controller.syncCloud();
      await repository.cloud.entered.future;
      expect(closing, isNotNull);
      var closed = false;
      final observed = closing!.then((_) => closed = true);
      await turn();
      expect(closed, isFalse);
      repository.cloud.open();
      await syncing;
      await observed;
    },
  );

  test(
    'offline catalog publication remains owned until its write finishes',
    () async {
      final publishing = controller.syncOfflineTracks([_offline]);
      await repository.offline.entered.future;
      var closed = false;
      final closing = controller.close().then((_) => closed = true);
      await turn();
      expect(closed, isFalse);
      repository.offline.open();
      await publishing;
      await closing;
      expect(await database.getTrackById(_offline.id), isNotNull);
    },
  );

  test('all queued collection edits drain after closing admission', () async {
    await database.upsertTracks([_cloud]);
    controller.seedTracksForTesting([_cloud]);
    final adding = controller.setFavorites([_cloud.id], true);
    final removing = controller.setFavorites([_cloud.id], false);
    await repository.favorite.entered.future;
    var closed = false;
    final closing = controller.close().then((_) => closed = true);
    await turn();
    expect(closed, isFalse);
    repository.favorite.open();
    await Future.wait([adding, removing, closing]);
    expect(repository.favoriteWrites, [true, false]);
    expect(await database.getFavoriteIds(), isEmpty);
  });

  test(
    'failed accepted mutations release their lease and keep caller error',
    () async {
      repository.failClear = true;
      final clearing = controller.clearCloudData();
      final failure = expectLater(clearing, throwsStateError);
      await repository.clear.entered.future;
      final closing = controller.close();
      repository.clear.open();
      await failure;
      await closing;
      expect(identical(controller.close(), closing), isTrue);
    },
  );

  test('closed controller rejects new work without touching repository or preferences', () async {
    final closing = controller.close();
    expect(identical(controller.close(), closing), isTrue);
    await closing;
    final roots = controller.localFolders;
    await controller.setCloudRoot(cid: 'late', name: 'Late root');
    await controller.syncCloud();
    await controller.syncAll();
    await controller.clearCloudData();
    await controller.syncOfflineTracks([_offline]);
    await controller.enrichCloudMetadata();
    await controller.initialize();
    await controller.restoreLocalSources();
    await controller.addLocalFolder('/late');
    final importing = await controller.importLocalFiles(['/late/song.flac']);
    final documents = await controller.importLocalTracks([_offline]);
    await expectLater(
      controller.reloadCatalog(minimumRevision: 0),
      throwsA(isA<LibraryCatalogUnavailableException>()),
    );
    await expectLater(
      controller.setFavorites([_cloud.id], true),
      throwsA(isA<LibraryCatalogUnavailableException>()),
    );
    expect(importing.cancelledCount, 1);
    expect(documents.cancelledCount, 1);
    expect(controller.localFolders, roots);
    expect(controller.cloudRootCid, '0');
    expect(repository.cloudCalls, 0);
    expect(repository.clearCalls, 0);
    expect(repository.offlineCalls, 0);
    expect(repository.metadataCalls, 0);
    expect(store.writes, isEmpty);
  });
}
