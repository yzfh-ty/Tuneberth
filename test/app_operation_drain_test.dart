import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart' show DatabaseException;
// Fault injection at the real preference acknowledgement boundary.
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:tuneberth/app/app_dependencies.dart';
import 'package:tuneberth/core/auth/auth_session.dart';
import 'package:tuneberth/core/auth/token_store.dart';
import 'package:tuneberth/core/network/open115_client.dart';
import 'package:tuneberth/core/network/open115_gateway.dart';
import 'package:tuneberth/core/storage/app_preferences.dart';
import 'package:tuneberth/core/storage/music_database.dart';
import 'package:tuneberth/features/library/data/local_library_scanner.dart';
import 'package:tuneberth/features/library/data/local_metadata_reader.dart';
import 'package:tuneberth/features/library/data/tuneberth_library_repository.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/library/presentation/library_controller.dart';
import 'package:tuneberth/features/playback/data/media_kit_playback_engine.dart';
import 'package:tuneberth/features/playback/presentation/playback_coordinator.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('composition retains audio, Owner and database until accepted writers drain', () async {
    final previousStore = SharedPreferencesStorePlatform.instance;
    SharedPreferences.setMockInitialValues({});
    final events = <String>[];
    final store = _Store(events);
    SharedPreferencesStorePlatform.instance = store;
    final preferences = await AppPreferences.load();
    final database = await MusicDatabase.openInMemory();
    final client = Open115Client(
      httpClient: MockClient(
        (_) async => throw StateError('Unexpected network'),
      ),
    );
    final auth = AuthSession(tokenStore: InMemoryTokenStore(), client: client);
    final gateway = Open115Gateway(authSession: auth, client: client);
    final repository = _Repository(database, gateway, events);
    final library = LibraryController(
      authSession: auth,
      repository: repository,
      preferences: preferences,
    );
    final engine = _Engine(events);
    final playback = PlaybackCoordinator(
      engine: engine,
      cloudGateway: gateway,
      repository: repository,
      preferences: preferences,
    );
    var ownerClosed = false;
    final dependencies = AppDependencies(
      preferences: preferences,
      database: database,
      open115Client: client,
      authSession: auth,
      open115Gateway: gateway,
      libraryRepository: repository,
      libraryController: library,
      playbackEngine: engine,
      playbackCoordinator: playback,
      closeOwnerConnection: () async {
        // This callback is before DB close but after every UI consumer.
        expect(await database.getAllTracks(), isEmpty);
        expect(preferences.volume, 0.42);
        expect(
          events,
          containsAllInOrder(['catalog-commit', 'prefs-ack', 'audio-dispose']),
        );
        ownerClosed = true;
        events.add('owner-close');
      },
    );
    addTearDown(() async {
      repository.release();
      engine.release();
      store.release();
      await dependencies.dispose();
      SharedPreferencesStorePlatform.instance = previousStore;
    });
    await library.initialize();
    await playback.setVolume(0.7); // Also drains initial native configuration.
    await database.upsertTracks([
      const MusicTrack(
        id: '115:drain',
        sourceId: 'drain',
        sourceType: MusicSourceType.cloud115,
        title: 'Accepted before close',
      ),
    ]);
    events.clear();
    engine.gated = true;
    store.gated = true;
    final clearing = library.clearCloudData();
    final changingVolume = playback.setVolume(0.42);
    await Future.wait([repository.entered.future, engine.entered.future]);

    var closed = false;
    final closing = dependencies.dispose().then((_) => closed = true);
    await _eventTurns();
    expect(closed, isFalse);
    expect(ownerClosed, isFalse);
    expect(events, isNot(contains('audio-dispose')));
    expect(await database.getAllTracks(), hasLength(1));

    repository.release();
    await clearing;
    await _eventTurns();
    expect(await database.getAllTracks(), isEmpty);
    expect(closed, isFalse);
    expect(events, isNot(contains('audio-dispose')));

    engine.release();
    await store.entered.future;
    expect(closed, isFalse);
    expect(ownerClosed, isFalse);
    expect(events, isNot(contains('audio-dispose')));

    store.release();
    await changingVolume;
    await closing;
    expect(ownerClosed, isTrue);
    expect(
      events,
      containsAllInOrder([
        'catalog-commit',
        'prefs-ack',
        'audio-dispose',
        'owner-close',
      ]),
    );
    await expectLater(
      database.getAllTracks(),
      throwsA(isA<DatabaseException>()),
    );
  });
}

Future<void> _eventTurns() async {
  for (var index = 0; index < 8; index++) {
    await Future<void>.delayed(Duration.zero);
  }
}

class _Repository extends TuneberthLibraryRepository {
  _Repository(MusicDatabase database, Open115Gateway gateway, this.events)
    : super(
        database: database,
        cloudGateway: gateway,
        localScanner: LocalLibraryScanner(
          metadataReader: LocalMetadataReader(),
        ),
      );

  final List<String> events;
  final entered = Completer<void>();
  final _released = Completer<void>();

  void release() {
    if (!_released.isCompleted) _released.complete();
  }

  @override
  Future<void> clearCloudTracks() async {
    events.add('catalog-enter');
    entered.complete();
    // Models an accepted storage operation that cannot be cancelled once
    // entered. The actual mutation below still runs through real SQLite.
    await _released.future;
    await super.clearCloudTracks();
    events.add('catalog-commit');
  }
}

class _Engine extends NoopPlaybackEngine {
  _Engine(this.events);
  final List<String> events;
  bool gated = false;
  final entered = Completer<void>();
  final _released = Completer<void>();

  void release() {
    if (!_released.isCompleted) _released.complete();
  }

  @override
  Future<void> setVolume(double volume) async {
    if (!gated) return;
    events.add('native-enter');
    entered.complete();
    await _released.future;
    events.add('native-ack');
  }

  @override
  Future<void> dispose() async {
    events.add('audio-dispose');
    await super.dispose();
  }
}

class _Store extends InMemorySharedPreferencesStore {
  _Store(this.events) : super.empty();
  final List<String> events;
  bool gated = false;
  final entered = Completer<void>();
  final _released = Completer<void>();

  void release() {
    if (!_released.isCompleted) _released.complete();
  }

  @override
  Future<bool> setValue(String valueType, String key, Object value) async {
    if (gated && key.endsWith('tuneberth.playback.volume')) {
      events.add('prefs-enter');
      entered.complete();
      await _released.future;
      final confirmed = await super.setValue(valueType, key, value);
      events.add('prefs-ack');
      return confirmed;
    }
    return super.setValue(valueType, key, value);
  }
}
