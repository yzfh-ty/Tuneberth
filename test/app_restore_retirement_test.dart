import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart' show DatabaseException;
import 'package:tuneberth/app/app_dependencies.dart';
import 'package:tuneberth/app/offline_catalog_publication.dart';
import 'package:tuneberth/core/auth/auth_session.dart';
import 'package:tuneberth/core/auth/auth_tokens.dart';
import 'package:tuneberth/core/auth/cloud115_user.dart';
import 'package:tuneberth/core/auth/token_store.dart';
import 'package:tuneberth/core/lifecycle/runtime_graph_lifecycle.dart';
import 'package:tuneberth/core/network/open115_client.dart';
import 'package:tuneberth/core/network/open115_gateway.dart';
import 'package:tuneberth/core/network/open115_models.dart';
import 'package:tuneberth/core/storage/app_preferences.dart';
import 'package:tuneberth/core/storage/music_database.dart';
import 'package:tuneberth/features/library/data/local_library_scanner.dart';
import 'package:tuneberth/features/library/data/local_metadata_reader.dart';
import 'package:tuneberth/features/library/data/tuneberth_library_repository.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/library/presentation/library_controller.dart';
import 'package:tuneberth/features/offline/data/offline_download_manager.dart';
import 'package:tuneberth/features/playback/data/media_kit_playback_engine.dart';
import 'package:tuneberth/features/playback/domain/playback_source.dart';
import 'package:tuneberth/features/playback/presentation/playback_coordinator.dart';

const _initialTokens = AuthTokens(
  accessToken: 'fixture-initial-access',
  refreshToken: 'fixture-initial-refresh',
);

final class _Gate {
  final entered = Completer<void>();
  final _released = Completer<void>();

  Future<void> hold() {
    if (!entered.isCompleted) entered.complete();
    return _released.future;
  }

  void open() {
    if (!_released.isCompleted) _released.complete();
  }
}

final class _Tokens implements TokenStore {
  AuthTokens? tokens = _initialTokens;
  _Gate? reading;
  _Gate? writing;
  int reads = 0;
  int writes = 0;
  int clears = 0;
  bool loseWriteAck = false;

  @override
  Future<AuthTokens?> read() async {
    reads++;
    await reading?.hold();
    return tokens;
  }

  @override
  Future<void> write(AuthTokens value) async {
    writes++;
    tokens = value;
    await writing?.hold();
    if (loseWriteAck) {
      throw const TokenStoreException(TokenStoreErrorKind.unavailable);
    }
  }

  @override
  Future<void> clear() async {
    clears++;
    tokens = null;
  }
}

final class _Client extends Open115Client {
  _Client()
    : super(
        minRequestInterval: Duration.zero,
        httpClient: MockClient((_) async {
          throw StateError('Unexpected account HTTP request');
        }),
      );

  int profileRequests = 0;
  int refreshRequests = 0;

  @override
  Future<Cloud115User> getUserInfo(String accessToken) async {
    profileRequests++;
    return const Cloud115User(userId: 'fixture-user', userName: 'Fixture');
  }

  @override
  Future<AuthTokens> refreshToken(String refreshToken) async {
    refreshRequests++;
    return const AuthTokens(
      accessToken: 'fixture-rotated-access',
      refreshToken: 'fixture-rotated-refresh',
    );
  }
}

final class _Gateway extends Open115Gateway {
  _Gateway({required AuthSession account, required super.client})
    : super(authSession: account);

  _Gate? folders;
  int folderRequests = 0;

  @override
  Future<List<CloudFolder>> listFolders(String parentId) async {
    folderRequests++;
    await folders?.hold();
    return const [];
  }
}

final class _Engine extends NoopPlaybackEngine {
  int disposals = 0;
  bool failDispose = false;

  @override
  Future<void> dispose() async {
    disposals++;
    if (failDispose) throw StateError('Native disposal not confirmed');
    await super.dispose();
  }
}

final class _Downloads extends OfflineDownloadManager {
  _Downloads({
    required super.directory,
    required super.resolveSource,
    required Future<void> Function(List<MusicTrack>) publish,
    required http.Client Function() createClient,
    required Future<void> Function(int?) saveQuota,
  }) : super(
         accountId: () => 'fixture-user',
         sessionEpoch: () => 1,
         onCompletedTracksChanged: publish,
         clientFactory: createClient,
         saveStorageQuota: saveQuota,
         requireCatalogSync: true,
       );

  int suspensions = 0;
  int maintenanceDrains = 0;
  int closes = 0;

  @override
  Future<void> suspendForSystem() {
    suspensions++;
    return super.suspendForSystem();
  }

  @override
  Future<void> drainForMaintenance() {
    maintenanceDrains++;
    return super.drainForMaintenance();
  }

  @override
  Future<void> close() {
    closes++;
    return super.close();
  }
}

final class _Fixture {
  late final Directory root;
  late final MusicDatabase database;
  late final MusicDatabase observer;
  late final AppPreferences preferences;
  final tokens = _Tokens();
  final client = _Client();
  late final AuthSession account;
  late final _Gateway gateway;
  late final TuneberthLibraryRepository repository;
  late final LibraryController library;
  late final OfflineCatalogPublication publication;
  late final _Downloads downloads;
  final engine = _Engine();
  late final AppDependencies graph;
  final lifecycle = RuntimeGraphLifecycle.active();
  _Gate? quota;
  _Gate? publishing;
  bool holdPublication = false;
  int quotaWrites = 0;
  int publications = 0;
  int downloadRequests = 0;
  int maintenanceConnections = 0;
  int accountDisposals = 0;
  int gatewayDisposals = 0;
  int ownerCloses = 0;

  Future<void> initialize() async {
    SharedPreferences.setMockInitialValues({});
    preferences = await AppPreferences.load();
    root = await Directory.systemTemp.createTemp('tuneberth-restore-retire-');
    final path = p.join(root.path, 'library.sqlite');
    database = await MusicDatabase.open(customPath: path);
    observer = await MusicDatabase.open(customPath: path);
    account = AuthSession(tokenStore: tokens, client: client);
    await account.restore();
    gateway = _Gateway(account: account, client: client);
    repository = TuneberthLibraryRepository(
      database: database,
      cloudGateway: gateway,
      localScanner: LocalLibraryScanner(metadataReader: LocalMetadataReader()),
    );
    library = LibraryController(
      authSession: account,
      repository: repository,
      preferences: preferences,
      lifecycle: lifecycle,
    );
    publication = OfflineCatalogPublication(
      publishCatalog: (tracks) async {
        publications++;
        await repository.syncOfflineTracks(tracks);
        // Hold an ACK after the actual SQLite commit, not a fake write flag.
        if (holdPublication) await publishing!.hold();
      },
      catalogRevision: database.getCatalogRevision,
      refreshCatalog: (revision) =>
          library.reloadCatalog(minimumRevision: revision),
      isGraphActive: () => lifecycle.isActive,
    );
    final audio = List<int>.generate(4096, (index) => index % 251);
    downloads = _Downloads(
      directory: Directory(p.join(root.path, 'downloads')),
      resolveSource: (track, _) async => PlaybackSource(
        trackId: track.id,
        uri: Uri.parse('https://fixture.invalid/audio.flac'),
      ),
      publish: publication.publish,
      createClient: () => MockClient((_) async {
        downloadRequests++;
        return http.Response.bytes(audio, 200);
      }),
      saveQuota: (value) async {
        quotaWrites++;
        await quota?.hold();
        await preferences.setOfflineStorageQuotaBytes(value);
      },
    );
    await downloads.enqueue(
      MusicTrack(
        id: '115:fixture-audio',
        sourceId: 'fixture-audio',
        sourceType: MusicSourceType.cloud115,
        title: 'Durable offline fixture',
        extension: 'flac',
        fileSize: audio.length,
        sha1: sha1.convert(audio).toString(),
      ),
    );
    await downloads.waitForIdle();
    expect(downloads.entries.single.isComplete, isTrue);
    final playback = PlaybackCoordinator(
      engine: engine,
      cloudGateway: gateway,
      repository: repository,
      preferences: preferences,
      offlineDownloads: downloads,
      lifecycle: lifecycle,
    );
    graph = AppDependencies(
      preferences: preferences,
      database: database,
      open115Client: client,
      authSession: account,
      open115Gateway: gateway,
      libraryRepository: repository,
      libraryController: library,
      playbackEngine: engine,
      playbackCoordinator: playback,
      offlineDownloads: downloads,
      offlineCatalogPublication: publication,
      lifecycle: lifecycle,
      ensureOwnerMaintenance: () async => maintenanceConnections++,
      disposeAuthSession: () {
        accountDisposals++;
        account.dispose();
      },
      disposeCloudGateway: () {
        gatewayDisposals++;
        gateway.dispose();
      },
      closeOwnerConnection: () async => ownerCloses++,
    );
    await playback.setVolume(0.7);
  }

  Future<void> close() async {
    tokens.reading?.open();
    tokens.writing?.open();
    gateway.folders?.open();
    quota?.open();
    publishing?.open();
    engine.failDispose = false;
    tokens.loseWriteAck = false;
    // An explicit read can confirm a deliberately lost store ACK for cleanup.
    if (accountDisposals == 0) await account.restore();
    await graph.dispose();
    await observer.close();
    await root.delete(recursive: true);
  }
}

Future<void> _turns() async {
  for (var index = 0; index < 8; index++) {
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _Fixture fixture;

  setUp(() async {
    fixture = _Fixture();
    await fixture.initialize();
  });
  tearDown(() => fixture.close());

  test('restore retirement drains accepted external commands, token ACK and final catalog before DB close', () async {
    final write = fixture.tokens.writing = _Gate();
    final folders = fixture.gateway.folders = _Gate();
    final quota = fixture.quota = _Gate();
    final publication = fixture.publishing = _Gate();
    final connecting = fixture.graph.authSession.signInWithTokens(
      accessToken: 'fixture-replacement-access',
      refreshToken: 'fixture-replacement-refresh',
    );
    final browsing = fixture.graph.open115Gateway.listFolders('root');
    final saving = fixture.graph.offlineDownloads!.setStorageQuotaBytes(8192);
    await Future.wait([
      write.entered.future,
      folders.entered.future,
      quota.entered.future,
    ]);
    fixture.holdPublication = true;
    final beforeFinal = fixture.publications;
    var retired = false;
    final retiring = fixture.graph.retireForRestore();
    expect(fixture.graph.retireForRestore(), same(retiring));
    unawaited(retiring.then((_) => retired = true));
    await expectLater(fixture.graph.authSession.restore(), throwsStateError);
    await expectLater(fixture.graph.authSession.disconnect(), throwsStateError);
    await expectLater(
      fixture.graph.open115Gateway.listFolders('late'),
      throwsStateError,
    );
    await expectLater(
      fixture.graph.offlineDownloads!.setStorageQuotaBytes(16384),
      throwsStateError,
    );
    await _turns();
    expect(retired, isFalse);
    expect(fixture.downloads.suspensions, 0);
    expect(fixture.engine.disposals, 0);
    expect(fixture.maintenanceConnections, 1);
    expect(await fixture.database.getAllTracks(), hasLength(1));

    folders.open();
    await browsing;
    write.open();
    await connecting;
    await _turns();
    expect(retired, isFalse);
    expect(fixture.downloads.suspensions, 0);
    quota.open();
    await saving;
    await publication.entered.future;
    expect(fixture.publications, beforeFinal + 1);
    expect(fixture.downloads.maintenanceDrains, 1);
    expect(retired, isFalse);
    expect(fixture.engine.disposals, 0);
    expect(fixture.ownerCloses, 0);
    final offlineId = fixture.downloads.entries.single.localTrack.id;
    expect(await fixture.observer.getTrackById(offlineId), isNotNull);
    expect(await fixture.database.getAllTracks(), hasLength(1));
    publication.open();
    await retiring;
    expect(retired, isTrue);
    expect(fixture.graph.hasReleasedGraphResources, isTrue);
    expect(fixture.tokens.tokens!.accessToken, 'fixture-replacement-access');
    expect(fixture.tokens.writes, 1);
    expect(fixture.tokens.clears, 0);
    expect(fixture.quotaWrites, 1);
    expect(fixture.gateway.folderRequests, 1);
    expect(fixture.downloadRequests, 1);
    expect(fixture.engine.disposals, 1);
    expect(fixture.downloads.closes, 1);
    expect(fixture.ownerCloses, 1);
    expect(fixture.preferences.offlineStorageQuotaBytes, 8192);
    expect(await fixture.observer.getTrackById(offlineId), isNotNull);
    await expectLater(
      fixture.database.getAllTracks(),
      throwsA(isA<DatabaseException>()),
    );
  });

  test('raw startup account restore remains owned after public commands have drained', () async {
    final reading = fixture.tokens.reading = _Gate();
    final restoring = fixture.account.restore();
    await reading.entered.future;
    var retired = false;
    final retiring = fixture.graph.retireForRestore();
    unawaited(retiring.then((_) => retired = true));
    await _turns();
    expect(retired, isFalse);
    expect(fixture.engine.disposals, 0);
    expect(fixture.accountDisposals, 0);
    expect(await fixture.database.getAllTracks(), hasLength(1));
    reading.open();
    await restoring;
    await retiring;
    expect(fixture.tokens.tokens, same(_initialTokens));
    expect(fixture.tokens.clears, 0);
    expect(fixture.client.profileRequests, 2);
    expect(fixture.engine.disposals, 1);
    expect(fixture.accountDisposals, 1);
  });

  test('native close failure retries exact resource without reopening or replaying completed stages', () async {
    fixture.engine.failDispose = true;
    await expectLater(fixture.graph.retireForRestore(), throwsStateError);
    expect(fixture.graph.hasReleasedGraphResources, isFalse);
    expect(fixture.lifecycle.phase, RuntimeGraphPhase.retiring);
    expect(fixture.downloads.suspensions, 1);
    expect(fixture.downloads.maintenanceDrains, 1);
    expect(fixture.downloads.closes, 1);
    expect(fixture.gatewayDisposals, 0);
    expect(fixture.accountDisposals, 0);
    expect(fixture.ownerCloses, 0);
    expect(await fixture.database.getAllTracks(), hasLength(1));
    final publications = fixture.publications;
    await expectLater(fixture.graph.authSession.restore(), throwsStateError);
    await expectLater(
      fixture.graph.offlineDownloads!.retry('late'),
      throwsStateError,
    );
    fixture.engine.failDispose = false;
    await fixture.graph.retireForRestore();
    expect(fixture.engine.disposals, 2);
    expect(fixture.downloads.suspensions, 1);
    expect(fixture.downloads.maintenanceDrains, 1);
    expect(fixture.downloads.closes, 1);
    expect(fixture.publications, publications);
    expect(fixture.maintenanceConnections, 1);
    expect(fixture.gatewayDisposals, 1);
    expect(fixture.accountDisposals, 1);
    expect(fixture.ownerCloses, 1);
    expect(fixture.tokens.clears, 0);
    expect(fixture.downloadRequests, 1);
    expect(fixture.lifecycle.phase, RuntimeGraphPhase.retired);
    await fixture.graph.retireForRestore();
    expect(fixture.engine.disposals, 2);
    expect(fixture.downloads.closes, 1);
  });

  test('uncertain committed token write blocks retirement and is never replayed by retry', () async {
    fixture.tokens.loseWriteAck = true;
    await expectLater(
      fixture.graph.authSession.signInWithTokens(
        accessToken: 'fixture-committed-access',
        refreshToken: 'fixture-committed-refresh',
      ),
      throwsA(isA<TokenStoreException>()),
    );
    for (var attempt = 0; attempt < 2; attempt++) {
      await expectLater(
        fixture.graph.retireForRestore(),
        throwsA(isA<TokenStoreException>()),
      );
      expect(fixture.tokens.writes, 1);
      expect(fixture.tokens.clears, 0);
      expect(fixture.engine.disposals, 0);
      expect(fixture.ownerCloses, 0);
      expect(await fixture.database.getAllTracks(), hasLength(1));
    }
    expect(fixture.tokens.tokens!.accessToken, 'fixture-committed-access');
    fixture.tokens.loseWriteAck = false;
    await fixture.account.restore();
    await fixture.graph.retireForRestore();
    expect(fixture.tokens.writes, 1);
    expect(fixture.tokens.clears, 0);
    expect(fixture.engine.disposals, 1);
  });
}
