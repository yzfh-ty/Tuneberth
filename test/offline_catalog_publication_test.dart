import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:tuneberth/app/offline_catalog_publication.dart';
import 'package:tuneberth/core/auth/auth_session.dart';
import 'package:tuneberth/core/auth/token_store.dart';
import 'package:tuneberth/core/lifecycle/runtime_graph_lifecycle.dart';
import 'package:tuneberth/core/network/open115_client.dart';
import 'package:tuneberth/core/network/open115_gateway.dart';
import 'package:tuneberth/core/storage/music_database.dart';
import 'package:tuneberth/features/library/data/local_library_scanner.dart';
import 'package:tuneberth/features/library/data/local_metadata_reader.dart';
import 'package:tuneberth/features/library/data/tuneberth_library_repository.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/library/presentation/library_controller.dart';

MusicTrack _offline(String id) => MusicTrack(
  id: 'offline:$id',
  sourceId: id,
  sourceType: MusicSourceType.offline,
  title: id,
  extension: 'flac',
  filePath: '/offline/$id.flac',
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late MusicDatabase database;
  late MusicDatabase observer;
  late Open115Client client;
  late AuthSession account;
  late Open115Gateway gateway;
  late TuneberthLibraryRepository repository;
  late LibraryController library;
  late RuntimeGraphLifecycle lifecycle;

  setUp(() async {
    root = await Directory.systemTemp.createTemp(
      'tuneberth-offline-publication-',
    );
    final path = p.join(root.path, 'catalog.db');
    database = await MusicDatabase.open(customPath: path);
    observer = await MusicDatabase.open(customPath: path);
    client = Open115Client();
    account = AuthSession(client: client, tokenStore: InMemoryTokenStore());
    gateway = Open115Gateway(authSession: account, client: client);
    repository = TuneberthLibraryRepository(
      database: database,
      cloudGateway: gateway,
      localScanner: LocalLibraryScanner(metadataReader: LocalMetadataReader()),
    );
    lifecycle = RuntimeGraphLifecycle.active();
    library = LibraryController(
      authSession: account,
      repository: repository,
      lifecycle: lifecycle,
    );
  });

  tearDown(() async {
    await library.close();
    gateway.dispose();
    account.dispose();
    client.dispose();
    await observer.close();
    await database.close();
    await root.delete(recursive: true);
  });

  Future<void> turn() => Future<void>.delayed(Duration.zero);

  test(
    'production binding commits real SQLite before a read-only projection',
    () async {
      final lane = OfflineCatalogPublication.forGraph(
        repository: repository,
        database: database,
        library: library,
        lifecycle: lifecycle,
      );
      final track = _offline('live');
      await lane.publish([track]);
      expect((await observer.getAllTracks()).map((track) => track.id), [
        track.id,
      ]);
      expect(library.rawTracks.map((track) => track.id), [track.id]);
      expect(library.catalogRevision, await observer.getCatalogRevision());
      await database.setFavorites([track.id], true);
      await lane.publish([track.copyWith(title: 'Updated')]);
      expect(await observer.getFavoriteIds(), {track.id});
      expect(library.rawTracks.single.title, 'Updated');
      await lane.sealAndDrain();
    },
  );

  test(
    'final publication after library drain writes DB and skips retired UI',
    () async {
      final lane = OfflineCatalogPublication.forGraph(
        repository: repository,
        database: database,
        library: library,
        lifecycle: lifecycle,
      );
      final track = _offline('retired');
      await lane.publish([track]);
      lifecycle.retire();
      library.beginRetirement();
      await library.drainForRetirement();
      await lane.publish([track.copyWith(title: 'Final durable metadata')]);
      expect(
        (await observer.getTrackById(track.id))!.title,
        'Final durable metadata',
      );
      expect(library.rawTracks.single.title, 'retired');
      await lane.sealAndDrain();
      final revision = await observer.getCatalogRevision();
      await expectLater(lane.publish([]), throwsStateError);
      expect(await observer.getCatalogRevision(), revision);
    },
  );

  test(
    'snapshots freeze caller lists and serialize queued DB acknowledgements',
    () async {
      final gate = _Gate();
      final seen = <List<String>>[];
      final lane = OfflineCatalogPublication(
        publishCatalog: (tracks) async {
          seen.add(tracks.map((track) => track.id).toList());
          if (seen.length == 1) await gate.hold();
          await repository.syncOfflineTracks(tracks);
        },
        catalogRevision: database.getCatalogRevision,
        refreshCatalog: (_) async {},
        isGraphActive: () => false,
      );
      final first = _offline('first');
      final second = _offline('second');
      final selected = [first];
      final one = lane.publish(selected);
      selected
        ..clear()
        ..add(second);
      final two = lane.publish(selected);
      selected.clear();
      await gate.entered.future;
      expect(seen, [
        [first.id],
      ]);
      var drained = false;
      final seal = lane.sealAndDrain().then((_) => drained = true);
      await turn();
      expect(drained, isFalse);
      await expectLater(lane.publish([_offline('late')]), throwsStateError);
      gate.open();
      await Future.wait([one, two, seal]);
      expect(seen, [
        [first.id],
        [second.id],
      ]);
      expect((await observer.getAllTracks()).single.id, second.id);
    },
  );

  test(
    'seal waits a real committed publication whose response is held',
    () async {
      final gate = _Gate();
      var writes = 0;
      final lane = OfflineCatalogPublication(
        publishCatalog: (tracks) async {
          writes++;
          await repository.syncOfflineTracks(tracks);
          await gate.hold();
        },
        catalogRevision: database.getCatalogRevision,
        refreshCatalog: (_) async {},
        isGraphActive: () => false,
      );
      final track = _offline('ack-held');
      final publishing = lane.publish([track]);
      await gate.entered.future;
      expect(await observer.getTrackById(track.id), isNotNull);
      var drained = false;
      final sealing = lane.sealAndDrain();
      expect(identical(sealing, lane.sealAndDrain()), isTrue);
      unawaited(sealing.then((_) => drained = true));
      await turn();
      expect(drained, isFalse);
      gate.open();
      await publishing;
      await sealing;
      expect(writes, 1);
    },
  );

  test('retirement during revision read prevents a new UI refresh', () async {
    final gate = _Gate();
    var active = true;
    var refreshes = 0;
    final lane = OfflineCatalogPublication(
      publishCatalog: repository.syncOfflineTracks,
      catalogRevision: () async {
        await gate.hold();
        return database.getCatalogRevision();
      },
      refreshCatalog: (_) async => refreshes++,
      isGraphActive: () => active,
    );
    final publication = lane.publish([_offline('retiring')]);
    await gate.entered.future;
    active = false;
    gate.open();
    await publication;
    await lane.sealAndDrain();
    expect(refreshes, 0);
  });

  test(
    'seal retains a live refresh already accepted before retirement',
    () async {
      final gate = _Gate();
      var active = true;
      final lane = OfflineCatalogPublication(
        publishCatalog: repository.syncOfflineTracks,
        catalogRevision: database.getCatalogRevision,
        refreshCatalog: (_) => gate.hold(),
        isGraphActive: () => active,
      );
      final publishing = lane.publish([_offline('refresh-held')]);
      await gate.entered.future;
      active = false;
      var drained = false;
      final sealing = lane.sealAndDrain().then((_) => drained = true);
      await turn();
      expect(drained, isFalse);
      gate.open();
      await Future.wait([publishing, sealing]);
    },
  );

  test(
    'uncertain committed response is never automatically replayed',
    () async {
      var writes = 0;
      final lane = OfflineCatalogPublication(
        publishCatalog: (tracks) async {
          writes++;
          await repository.syncOfflineTracks(tracks);
          throw StateError('Lost acknowledgement after real commit');
        },
        catalogRevision: database.getCatalogRevision,
        refreshCatalog: (_) async {},
        isGraphActive: () => false,
      );
      final track = _offline('uncertain');
      await expectLater(lane.publish([track]), throwsStateError);
      final revision = await observer.getCatalogRevision();
      final sealing = lane.sealAndDrain();
      await expectLater(sealing, throwsStateError);
      expect(identical(sealing, lane.sealAndDrain()), isTrue);
      expect(writes, 1);
      expect(await observer.getTrackById(track.id), isNotNull);
      expect(await observer.getCatalogRevision(), revision);
    },
  );

  test(
    'only a fresh explicit complete snapshot supersedes a historical failure',
    () async {
      var writes = 0;
      final lane = OfflineCatalogPublication(
        publishCatalog: (tracks) async {
          writes++;
          await repository.syncOfflineTracks(tracks);
          if (writes == 1) throw StateError('First acknowledgement lost');
        },
        catalogRevision: database.getCatalogRevision,
        refreshCatalog: (_) async {},
        isGraphActive: () => false,
      );
      final track = _offline('retry-confirmation');
      await expectLater(lane.publish([track]), throwsStateError);
      expect(writes, 1);
      await lane.publish([track.copyWith(title: 'Confirmed final snapshot')]);
      await lane.sealAndDrain();
      expect(writes, 2);
      expect(
        (await observer.getAllTracks()).single.title,
        'Confirmed final snapshot',
      );
    },
  );

  test(
    'writer can synchronously reenter seal after its lease was installed',
    () async {
      late OfflineCatalogPublication lane;
      Future<void>? sealing;
      lane = OfflineCatalogPublication(
        publishCatalog: (tracks) async {
          sealing = lane.sealAndDrain();
          await repository.syncOfflineTracks(tracks);
        },
        catalogRevision: database.getCatalogRevision,
        refreshCatalog: (_) async {},
        isGraphActive: () => false,
      );
      await lane.publish([_offline('reentrant')]);
      await sealing;
      expect((await observer.getAllTracks()).single.id, 'offline:reentrant');
      await expectLater(lane.publish([]), throwsStateError);
    },
  );

  test('rejects non-offline input before entering the writer', () async {
    var writes = 0;
    final lane = OfflineCatalogPublication(
      publishCatalog: (_) async => writes++,
      catalogRevision: () async => 0,
      refreshCatalog: (_) async {},
      isGraphActive: () => false,
    );
    await expectLater(
      lane.publish([
        _offline('wrong').copyWith(sourceType: MusicSourceType.local),
      ]),
      throwsArgumentError,
    );
    await lane.sealAndDrain();
    expect(writes, 0);
  });
}
