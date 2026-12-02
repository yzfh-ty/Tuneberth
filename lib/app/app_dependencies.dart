import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../core/auth/auth_session.dart';
import '../core/auth/token_store.dart';
import '../core/network/open115_client.dart';
import '../core/network/open115_config.dart';
import '../core/network/open115_gateway.dart';
import '../core/storage/app_preferences.dart';
import '../core/storage/music_database.dart';
import '../features/library/data/local_library_scanner.dart';
import '../features/library/data/local_metadata_reader.dart';
import '../features/library/data/tuneberth_library_repository.dart';
import '../features/library/presentation/library_controller.dart';
import '../features/playback/data/media_kit_playback_engine.dart';
import '../features/playback/domain/playback_engine.dart';
import '../features/playback/presentation/playback_coordinator.dart';

/// Holds wired application services and manages graceful resource disposal.
class AppDependencies {
  AppDependencies({
    required this.preferences,
    required this.database,
    required this.open115Client,
    required this.authSession,
    required this.open115Gateway,
    required this.libraryRepository,
    required this.libraryController,
    required this.playbackEngine,
    required this.playbackCoordinator,
  });

  final AppPreferences? preferences;
  final MusicDatabase? database;
  final Open115Client open115Client;
  final AuthSession authSession;
  final Open115Gateway open115Gateway;
  final TuneberthLibraryRepository? libraryRepository;
  final LibraryController libraryController;
  final PlaybackEngine playbackEngine;
  final PlaybackCoordinator playbackCoordinator;

  /// Creates the full production dependency graph for Windows/Linux/Android.
  static Future<AppDependencies> createLive() async {
    MediaKitPlaybackEngine.ensureInitialized();
    final preferences = await AppPreferences.load();
    final database = await MusicDatabase.open();
    final supportDir = await getApplicationSupportDirectory();
    final coverCacheDir = Directory(p.join(supportDir.path, 'covers'));

    final client = Open115Client();
    final tokenStore = SecureTokenStore();
    final authSession = AuthSession(
      tokenStore: tokenStore,
      client: client,
      appId: preferences.open115AppId,
    );
    final gateway = Open115Gateway(authSession: authSession, client: client);
    final metadataReader = LocalMetadataReader(
      coverCacheDirectory: coverCacheDir,
    );
    final scanner = LocalLibraryScanner(metadataReader: metadataReader);
    final repository = TuneberthLibraryRepository(
      database: database,
      cloudGateway: gateway,
      localScanner: scanner,
    );
    final libraryController = LibraryController(
      authSession: authSession,
      repository: repository,
      preferences: preferences,
    );
    final engine = MediaKitPlaybackEngine();
    final playbackCoordinator = PlaybackCoordinator(
      engine: engine,
      cloudGateway: gateway,
      repository: repository,
      preferences: preferences,
    );

    final deps = AppDependencies(
      preferences: preferences,
      database: database,
      open115Client: client,
      authSession: authSession,
      open115Gateway: gateway,
      libraryRepository: repository,
      libraryController: libraryController,
      playbackEngine: engine,
      playbackCoordinator: playbackCoordinator,
    );

    // Hydrate cached SQLite library immediately and restore 115 session in background.
    unawaited(libraryController.initialize());
    unawaited(authSession.restore());

    return deps;
  }

  /// Creates a lightweight, self-contained dependency graph suitable for widget
  /// tests and preview runs without native player or disk side effects.
  static AppDependencies createInMemory({
    TokenStore? tokenStore,
    Open115Client? open115Client,
    PlaybackEngine? playbackEngine,
    AppPreferences? preferences,
    MusicDatabase? database,
  }) {
    final client = open115Client ?? Open115Client();
    final authSession = AuthSession(
      tokenStore: tokenStore ?? InMemoryTokenStore(),
      client: client,
      appId: preferences?.open115AppId ?? Open115Config.defaultAppId,
    );
    final gateway = Open115Gateway(authSession: authSession, client: client);
    final repository = database == null
        ? null
        : TuneberthLibraryRepository(
            database: database,
            cloudGateway: gateway,
            localScanner: LocalLibraryScanner(
              metadataReader: LocalMetadataReader(),
            ),
          );
    final libraryController = LibraryController(
      authSession: authSession,
      repository: repository,
      preferences: preferences,
    );
    final engine = playbackEngine ?? NoopPlaybackEngine();
    final playbackCoordinator = PlaybackCoordinator(
      engine: engine,
      cloudGateway: gateway,
      repository: repository,
      preferences: preferences,
    );

    return AppDependencies(
      preferences: preferences,
      database: database,
      open115Client: client,
      authSession: authSession,
      open115Gateway: gateway,
      libraryRepository: repository,
      libraryController: libraryController,
      playbackEngine: engine,
      playbackCoordinator: playbackCoordinator,
    );
  }

  Future<void> dispose() async {
    playbackCoordinator.dispose();
    await playbackEngine.dispose();
    libraryController.dispose();
    authSession.dispose();
    open115Client.dispose();
    await database?.close();
  }
}
