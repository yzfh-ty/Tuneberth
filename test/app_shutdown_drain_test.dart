import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
// Exercise the actual durable preference acknowledgement boundary.
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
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
import 'package:tuneberth/features/offline/domain/offline_download.dart';
import 'package:tuneberth/features/offline/domain/offline_downloads.dart';
import 'package:tuneberth/features/playback/data/media_kit_playback_engine.dart';
import 'package:tuneberth/features/playback/domain/playback_engine.dart';
import 'package:tuneberth/features/playback/domain/playback_session_snapshot.dart';
import 'package:tuneberth/features/playback/domain/playback_source.dart';
import 'package:tuneberth/features/playback/domain/system_media_session.dart';
import 'package:tuneberth/features/playback/presentation/playback_coordinator.dart';

const _tokens = AuthTokens(
  accessToken: 'shutdown-initial-access',
  refreshToken: 'shutdown-initial-refresh',
);
const _track = MusicTrack(
  id: 'offline:shutdown-copy',
  sourceId: 'shutdown-copy',
  sourceType: MusicSourceType.offline,
  title: 'Final durable copy',
  filePath: '/fixture/shutdown-copy.flac',
  extension: 'flac',
);

final class _Gate {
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

final class _Tokens implements TokenStore {
  AuthTokens? value = _tokens;
  _Gate? reading;
  _Gate? writing;
  bool loseWriteAck = false;
  int writes = 0;
  int clears = 0;

  @override
  Future<AuthTokens?> read() async {
    await reading?.hold();
    return value;
  }

  @override
  Future<void> write(AuthTokens tokens) async {
    writes++;
    value = tokens;
    await writing?.hold();
    if (loseWriteAck) {
      throw const TokenStoreException(TokenStoreErrorKind.unavailable);
    }
  }

  @override
  Future<void> clear() async {
    clears++;
    value = null;
  }
}

final class _Preferences extends InMemorySharedPreferencesStore {
  _Preferences() : super.empty();
  _Gate? theme;
  bool rejectSession = false;
  int themeWrites = 0;
  @override
  Future<bool> setValue(String type, String key, Object value) async {
    if (key.endsWith('tuneberth.theme_mode')) {
      themeWrites++;
      final result = await super.setValue(type, key, value);
      await theme?.hold();
      return result;
    }
    if (rejectSession && key.endsWith('tuneberth.playback.session')) {
      return false;
    }
    return super.setValue(type, key, value);
  }
}

final class _Client extends Open115Client {
  _Client()
    : super(
        httpClient: MockClient((_) async {
          throw StateError('Unexpected shutdown fixture network');
        }),
      );
  int disposals = 0;
  @override
  Future<Cloud115User> getUserInfo(String accessToken) async =>
      const Cloud115User(userId: 'fixture-user', userName: 'Fixture');
  @override
  void dispose() {
    disposals++;
    super.dispose();
  }
}

final class _Gateway extends Open115Gateway {
  _Gateway(AuthSession account, Open115Client client)
    : super(authSession: account, client: client);
  _Gate? folders;
  int calls = 0;
  int disposals = 0;
  @override
  Future<List<CloudFolder>> listFolders(String parentId) async {
    calls++;
    await folders?.hold();
    return const [];
  }

  @override
  void dispose() {
    disposals++;
    super.dispose();
  }
}

final class _Engine extends NoopPlaybackEngine {
  int disposals = 0;
  @override
  Future<void> dispose() async {
    disposals++;
    await super.dispose();
  }
}

final class _Downloads extends ChangeNotifier implements OfflineDownloads {
  _Gate? command;
  Future<void> Function()? afterAck;
  int cancellations = 0;
  bool closed = false;
  @override
  OfflineConnectionState get connectionState => OfflineConnectionState.ready;
  @override
  String? get errorMessage => null;
  @override
  List<OfflineDownload> get entries => const [];
  @override
  int? get storageQuotaBytes => null;
  @override
  int get storageCommittedBytes => 0;
  @override
  OfflineDownload? entryFor(MusicTrack track) => null;
  @override
  Future<void> cancel(String id) async {
    cancellations++;
    await command?.hold();
    expect(closed, isFalse);
    await afterAck?.call();
  }

  @override
  Future<void> enqueue(MusicTrack track) async {}
  @override
  Future<OfflineEnqueueBatchResult> enqueueBatch(
    Iterable<MusicTrack> tracks,
  ) async =>
      const OfflineEnqueueBatchResult(accepted: 0, skipped: 0, failed: 0);
  @override
  Future<void> pause(String id) async {}
  @override
  Future<void> resume(String id) async {}
  @override
  Future<void> retry(String id) async {}
  @override
  Future<void> remove(String id) async {}
  @override
  Future<PlaybackSource?> resolveLocalSource(MusicTrack track) async => null;
  @override
  Future<void> setStorageQuotaBytes(int? value) async {}
}

final class _Media implements SystemMediaSession {
  bool failClose = false;
  int closes = 0;
  @override
  void bindControls(SystemMediaControls controls) {}
  @override
  Future<void> updateMetadata(MusicTrack? track) async {}
  @override
  Future<void> updateQueueMetadata(
    List<MusicTrack> tracks,
    int currentIndex,
  ) async {}
  @override
  Future<void> updatePlaybackState(
    PlaybackState state, {
    bool canGoNext = false,
    bool canGoPrevious = false,
  }) async {}
  @override
  Future<void> dispose() async {
    closes++;
    if (failClose) throw StateError('Optional media close unconfirmed');
  }
}

final class _Fixture {
  final tokens = _Tokens();
  final client = _Client();
  final engine = _Engine();
  final downloads = _Downloads();
  final media = _Media();
  late final Directory root;
  late final MusicDatabase database;
  late final MusicDatabase observer;
  late final AppPreferences preferences;
  late final AuthSession account;
  late final _Gateway gateway;
  late final LibraryController library;
  late final OfflineCatalogPublication publication;
  late final AppDependencies graph;
  final lifecycle = RuntimeGraphLifecycle.active();
  _Gate? publicationAck;
  bool losePublicationAck = false;
  Future<void> Function()? onDownloadClose;
  int publicationWrites = 0;
  int downloadCloses = 0;
  int accountDisposals = 0;
  int ownerCloses = 0;
  int maintenanceConnections = 0;

  Future<void> initialize() async {
    preferences = await AppPreferences.load();
    root = await Directory.systemTemp.createTemp('tuneberth-shutdown-');
    final path = p.join(root.path, 'library.sqlite');
    database = await MusicDatabase.open(customPath: path);
    observer = await MusicDatabase.open(customPath: path);
    account = AuthSession(tokenStore: tokens, client: client);
    await account.restore();
    gateway = _Gateway(account, client);
    final repository = TuneberthLibraryRepository(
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
        publicationWrites++;
        await repository.syncOfflineTracks(tracks);
        await publicationAck?.hold();
        if (losePublicationAck) throw StateError('Catalog ACK unavailable');
      },
      catalogRevision: database.getCatalogRevision,
      refreshCatalog: (revision) =>
          library.reloadCatalog(minimumRevision: revision),
      isGraphActive: () => lifecycle.isActive,
    );
    final playback = PlaybackCoordinator(
      engine: engine,
      cloudGateway: gateway,
      repository: repository,
      preferences: preferences,
      offlineDownloads: downloads,
      mediaSession: media,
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
      closeOfflineDownloads: () async {
        downloadCloses++;
        downloads.closed = true;
        await onDownloadClose?.call();
      },
      disposeAuthSession: () {
        accountDisposals++;
        account.dispose();
      },
      closeOwnerConnection: () async => ownerCloses++,
    );
    await graph.playbackCoordinator.setVolume(0.7);
  }

  Future<void> close() async {
    tokens.reading?.open();
    tokens.writing?.open();
    gateway.folders?.open();
    downloads.command?.open();
    publicationAck?.open();
    try {
      await graph.dispose();
    } catch (_) {
      // The media failure test intentionally retains its original failed
      // Future after every real graph resource has already been released.
      if (!graph.hasReleasedGraphResources) rethrow;
    }
    downloads.dispose();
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
  late SharedPreferencesStorePlatform previousStore;
  late _Preferences store;
  late _Fixture fixture;
  setUp(() async {
    previousStore = SharedPreferencesStorePlatform.instance;
    SharedPreferences.setMockInitialValues({});
    store = _Preferences();
    SharedPreferencesStorePlatform.instance = store;
    fixture = _Fixture();
    await fixture.initialize();
  });
  tearDown(() async {
    store.theme?.open();
    store.rejectSession = false;
    await fixture.close();
    SharedPreferencesStorePlatform.instance = previousStore;
  });

  test('ordinary exit drains complete external ACKs, final publication and durable preference tail before releasing stores', () async {
    final tokenAck = fixture.tokens.writing = _Gate();
    final folderAck = fixture.gateway.folders = _Gate();
    final downloadAck = fixture.downloads.command = _Gate();
    final catalogAck = fixture.publicationAck = _Gate();
    final prefsAck = store.theme = _Gate();
    var projected = false;
    fixture.downloads.afterAck = () async {
      // Models the real Android facade's post-ACK read-only catalog handoff.
      await fixture.library.reloadCatalog(minimumRevision: 0);
      projected = true;
    };
    Future<void>? publishing;
    Future<void>? saving;
    fixture.onDownloadClose = () async {
      publishing = fixture.publication.publish([_track]);
      saving = fixture.preferences.setThemeMode(ThemeMode.light);
      // The owner separately drains these already accepted complete tails.
      unawaited(publishing);
      unawaited(saving);
    };
    final signingIn = fixture.graph.authSession.signInWithTokens(
      accessToken: 'shutdown-new-access',
      refreshToken: 'shutdown-new-refresh',
    );
    final browsing = fixture.graph.open115Gateway.listFolders('root');
    final cancelling = fixture.graph.offlineDownloads!.cancel(
      'explicit-user-cancel',
    );
    await Future.wait([
      tokenAck.entered.future,
      folderAck.entered.future,
      downloadAck.entered.future,
    ]);
    var closed = false;
    final closing = fixture.graph.dispose();
    expect(fixture.graph.dispose(), same(closing));
    unawaited(closing.then((_) => closed = true));
    await expectLater(fixture.graph.authSession.disconnect(), throwsStateError);
    await expectLater(
      fixture.graph.open115Gateway.listFolders('late'),
      throwsStateError,
    );
    await expectLater(
      fixture.graph.offlineDownloads!.cancel('late'),
      throwsStateError,
    );
    await _turns();
    expect(closed, isFalse);
    expect(fixture.downloadCloses, 0);
    expect(fixture.client.disposals, 0);
    expect(fixture.accountDisposals, 0);
    expect(fixture.ownerCloses, 0);
    expect(await fixture.database.getAllTracks(), isEmpty);
    tokenAck.open();
    folderAck.open();
    await Future.wait([signingIn, browsing]);
    await _turns();
    expect(closed, isFalse);
    expect(fixture.downloadCloses, 0);
    downloadAck.open();
    await cancelling;
    expect(projected, isTrue);
    await Future.wait([catalogAck.entered.future, prefsAck.entered.future]);
    expect(await fixture.observer.getTrackById(_track.id), isNotNull);
    expect(closed, isFalse);
    expect(fixture.client.disposals, 0);
    expect(fixture.accountDisposals, 0);
    expect(fixture.ownerCloses, 0);
    expect(fixture.downloadCloses, 1);
    catalogAck.open();
    await publishing;
    await _turns();
    expect(closed, isFalse);
    expect(fixture.client.disposals, 0);
    expect(await fixture.database.getAllTracks(), hasLength(1));
    prefsAck.open();
    await saving;
    await closing;
    expect(closed, isTrue);
    expect(fixture.maintenanceConnections, 0);
    expect(fixture.tokens.clears, 0);
    expect(fixture.tokens.writes, 1);
    expect(fixture.tokens.value!.accessToken, 'shutdown-new-access');
    expect(fixture.downloads.cancellations, 1);
    expect(fixture.gateway.calls, 1);
    expect(fixture.publicationWrites, 1);
    expect(store.themeWrites, 1);
    expect(fixture.preferences.themeMode, ThemeMode.light);
    expect(fixture.client.disposals, 1);
    expect(fixture.ownerCloses, 1);
    await expectLater(
      fixture.database.getAllTracks(),
      throwsA(isA<DatabaseException>()),
    );
  });

  test('ordinary exit retains raw account restoration and its actual store read without signing out', () async {
    final read = fixture.tokens.reading = _Gate();
    final restoring = fixture.account.restore();
    await read.entered.future;
    var closed = false;
    final closing = fixture.graph.dispose().then((_) => closed = true);
    await _turns();
    expect(closed, isFalse);
    expect(fixture.client.disposals, 0);
    expect(fixture.accountDisposals, 0);
    expect(fixture.ownerCloses, 0);
    expect(await fixture.database.getAllTracks(), isEmpty);
    read.open();
    await restoring;
    await closing;
    expect(fixture.tokens.value, same(_tokens));
    expect(fixture.tokens.clears, 0);
    expect(fixture.tokens.writes, 0);
    expect(fixture.client.disposals, 1);
    expect(fixture.maintenanceConnections, 0);
  });

  test('ordinary exit waits a lost token write ACK but tolerates its settled uncertainty without replay', () async {
    final ack = fixture.tokens.writing = _Gate();
    fixture.tokens.loseWriteAck = true;
    final signingIn = fixture.graph.authSession.signInWithTokens(
      accessToken: 'shutdown-committed-access',
      refreshToken: 'shutdown-committed-refresh',
    );
    final failedSignIn = expectLater(
      signingIn,
      throwsA(isA<TokenStoreException>()),
    );
    await ack.entered.future;
    var closed = false;
    final closing = fixture.graph.dispose().then((_) => closed = true);
    await _turns();
    expect(closed, isFalse);
    expect(fixture.tokens.writes, 1);
    expect(fixture.client.disposals, 0);
    ack.open();
    await failedSignIn;
    await closing;
    expect(fixture.graph.hasReleasedGraphResources, isTrue);
    expect(fixture.tokens.value!.accessToken, 'shutdown-committed-access');
    expect(fixture.tokens.writes, 1);
    expect(fixture.tokens.clears, 0);
    expect(fixture.maintenanceConnections, 0);
    expect(fixture.ownerCloses, 1);
  });

  test('ordinary exit keeps its tolerant session storage policy', () async {
    await fixture.database.upsertTracks([_track]);
    await fixture.preferences.setPlaybackSession(
      PlaybackSessionSnapshot(
        queueIds: [_track.id],
        currentIndex: 0,
        position: const Duration(seconds: 17),
      ),
    );
    await fixture.graph.playbackCoordinator.restoreSession(
      availableTracks: [_track],
    );
    store.rejectSession = true;
    await fixture.graph.dispose();
    expect(fixture.graph.hasReleasedGraphResources, isTrue);
    expect(fixture.engine.disposals, 1);
    expect(fixture.client.disposals, 1);
    expect(fixture.tokens.clears, 0);
  });

  test('ordinary exit settles an uncertain committed catalog without replaying its write', () async {
    fixture.losePublicationAck = true;
    await expectLater(fixture.publication.publish([_track]), throwsStateError);
    expect(await fixture.observer.getTrackById(_track.id), isNotNull);
    final revision = await fixture.observer.getCatalogRevision();
    await fixture.graph.dispose();
    expect(fixture.graph.hasReleasedGraphResources, isTrue);
    expect(fixture.publicationWrites, 1);
    expect(await fixture.observer.getCatalogRevision(), revision);
    expect(await fixture.observer.getTrackById(_track.id), isNotNull);
    expect(fixture.tokens.clears, 0);
    expect(fixture.maintenanceConnections, 0);
  });

  test('optional media failure keeps the original failed Future after actual resources are released', () async {
    fixture.media.failClose = true;
    final first = fixture.graph.dispose();
    await expectLater(first, throwsStateError);
    expect(fixture.graph.hasReleasedGraphResources, isTrue);
    expect(fixture.engine.disposals, 1);
    expect(fixture.ownerCloses, 1);
    expect(fixture.client.disposals, 1);
    expect(fixture.media.closes, 1);
    expect(fixture.graph.dispose(), same(first));
    await expectLater(fixture.graph.dispose(), throwsStateError);
    expect(fixture.media.closes, 1);
    expect(fixture.engine.disposals, 1);
    await expectLater(
      fixture.database.getAllTracks(),
      throwsA(isA<DatabaseException>()),
    );
  });
}
