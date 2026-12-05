import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:tuneberth/core/auth/auth_session.dart';
import 'package:tuneberth/core/auth/token_store.dart';
import 'package:tuneberth/core/network/open115_client.dart';
import 'package:tuneberth/core/network/open115_gateway.dart';
import 'package:tuneberth/core/storage/music_database.dart';
import 'package:tuneberth/features/library/data/local_library_scanner.dart';
import 'package:tuneberth/features/library/data/local_metadata_reader.dart';
import 'package:tuneberth/features/library/data/tuneberth_library_repository.dart';
import 'package:tuneberth/features/library/domain/library_catalog_snapshot.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/library/presentation/library_controller.dart';

const _saved = MusicTrack(
  id: 'local:saf:saved',
  sourceId: 'standalone:local:saf:saved',
  sourceType: MusicSourceType.local,
  title: 'Saved document',
  fileName: 'Saved.flac',
  extension: 'flac',
  filePath: 'content://fixture/document/saved',
  metadataLoaded: true,
);

class _Gate {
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

class _Repository extends TuneberthLibraryRepository {
  _Repository({required super.database, required Open115Gateway gateway})
    : super(
        cloudGateway: gateway,
        localScanner: LocalLibraryScanner(
          metadataReader: LocalMetadataReader(),
        ),
      );

  final selections = <Set<String>>[];
  _Gate? beforeRemove;
  _Gate? afterRemove;
  _Gate? nextLoad;
  _Gate? nextSourceLoad;
  bool failRemoval = false;
  bool failNextLoad = false;

  @override
  Future<List<String>> initializeLocalSources(
    List<String> fallbackRoots,
  ) async {
    final roots = await super.initializeLocalSources(fallbackRoots);
    final gate = nextSourceLoad;
    nextSourceLoad = null;
    await gate?.hold();
    return roots;
  }

  @override
  Future<LibraryCatalogSnapshot> loadCatalogSnapshot() async {
    if (failNextLoad) {
      failNextLoad = false;
      throw const FileSystemException('private fixture database path');
    }
    final snapshot = await super.loadCatalogSnapshot();
    final gate = nextLoad;
    nextLoad = null;
    await gate?.hold();
    return snapshot;
  }

  @override
  Future<Set<String>> removeImportedLocalTracks(
    Iterable<String> ids, {
    bool Function()? isCancelled,
  }) async {
    final selected = Set<String>.of(ids);
    selections.add(selected);
    await beforeRemove?.hold();
    if (failRemoval) {
      throw const FileSystemException('private fixture deletion path');
    }
    final removed = await super.removeImportedLocalTracks(
      selected,
      isCancelled: isCancelled,
    );
    await afterRemove?.hold();
    return removed;
  }
}

void main() {
  late MusicDatabase database;
  late Open115Client client;
  late AuthSession auth;
  late Open115Gateway gateway;
  late List<LibraryController> controllers;

  setUp(() async {
    database = await MusicDatabase.openInMemory();
    client = Open115Client(
      httpClient: MockClient((_) async {
        throw StateError('Unexpected fixture transport request');
      }),
    );
    auth = AuthSession(tokenStore: InMemoryTokenStore(), client: client);
    gateway = Open115Gateway(authSession: auth, client: client);
    controllers = [];
  });

  tearDown(() async {
    for (final controller in controllers) {
      await controller.close();
    }
    gateway.dispose();
    auth.dispose();
    client.dispose();
    await database.close();
  });

  _Repository repository() => _Repository(database: database, gateway: gateway);

  LibraryController controller([_Repository? repo]) {
    final value = LibraryController(authSession: auth, repository: repo);
    controllers.add(value);
    return value;
  }

  Future<int> seedWithLinks(List<MusicTrack> tracks) async {
    await database.upsertTracks(tracks);
    final playlist = await database.createPlaylist('Saved selection');
    await database.setFavorites(tracks.map((track) => track.id), true);
    await database.addTracksToPlaylist(
      playlist,
      tracks.map((track) => track.id),
    );
    return playlist;
  }

  test('removal returns only committed import IDs and reloads tracks, favorites and playlists', () async {
    final retained = _saved.copyWith(
      id: 'local:saf:retained',
      sourceId: 'standalone:local:saf:retained',
      filePath: 'content://fixture/document/retained',
    );
    final folder = _saved.copyWith(
      id: 'local:folder',
      sourceId: '/fixture/folder',
      filePath: '/fixture/folder/Saved.flac',
    );
    final cloud = _saved.copyWith(
      id: '115:cloud',
      sourceType: MusicSourceType.cloud115,
    );
    final offline = _saved.copyWith(
      id: 'offline:copy',
      sourceType: MusicSourceType.offline,
    );
    final tracks = [_saved, retained, folder, cloud, offline];
    final playlist = await seedWithLinks(tracks);
    final value = controller(repository());
    await value.initialize();
    final beforeRevision = value.tracksRevision;
    expect(value.isFavorite(_saved.id), isTrue);

    final removed = await value.removeImportedLocalTracks([
      _saved.id,
      _saved.id,
      folder.id,
      cloud.id,
      offline.id,
      'local:missing',
    ]);

    final remaining = tracks.skip(1).map((track) => track.id).toSet();
    expect(removed, {_saved.id});
    expect(() => removed.add('other'), throwsUnsupportedError);
    expect(value.rawTracks.map((track) => track.id).toSet(), remaining);
    expect(value.favoriteIds, remaining);
    expect(value.tracksRevision, greaterThan(beforeRevision));
    final updatedPlaylist = value.playlists.singleWhere(
      (item) => item.id == playlist,
    );
    expect(updatedPlaylist.trackIds.toSet(), remaining);
    expect(
      value.tracksForPlaylist(updatedPlaylist).map((track) => track.id).toSet(),
      remaining,
    );
    expect(value.isRemovingImportedLocalTracks, isFalse);
    expect(value.isScanning, isFalse);
    expect(value.errorMessage, isNull);
  });

  test(
    'the caller selection is snapshotted before the local task starts',
    () async {
      final retained = _saved.copyWith(
        id: 'local:saf:retained',
        sourceId: 'standalone:local:saf:retained',
        filePath: 'content://fixture/document/retained',
      );
      await seedWithLinks([_saved, retained]);
      final repo = repository();
      final value = controller(repo);
      final selected = [_saved.id];

      final removing = value.removeImportedLocalTracks(selected);
      selected
        ..clear()
        ..add(retained.id);

      expect(await removing, {_saved.id});
      expect(repo.selections, [
        {_saved.id},
      ]);
      expect(value.rawTracks.single.id, retained.id);
    },
  );

  test('removal waits for the same pending initialization before invoking the repository', () async {
    await seedWithLinks([_saved]);
    final repo = repository();
    final read = _Gate();
    repo.nextLoad = read;
    final value = controller(repo);
    final initialization = value.initialize();
    await read.entered.future;

    final removing = value.removeImportedLocalTracks([_saved.id]);
    await Future<void>.delayed(Duration.zero);
    expect(repo.selections, isEmpty);
    expect(value.isRemovingImportedLocalTracks, isTrue);
    expect(value.scanStatus, '正在移除本地导入…');
    read.open();
    await initialization;

    expect(await removing, {_saved.id});
    expect(value.rawTracks, isEmpty);
    expect(value.favoriteIds, isEmpty);
    expect(value.playlists.single.trackIds, isEmpty);
  });

  test('cancelScan revokes a pending removal and a later explicit request can succeed', () async {
    await seedWithLinks([_saved]);
    final repo = repository();
    final gate = _Gate();
    repo.beforeRemove = gate;
    final value = controller(repo);
    await value.initialize();

    final removing = value.removeImportedLocalTracks([_saved.id]);
    await gate.entered.future;
    expect(value.isRemovingImportedLocalTracks, isTrue);
    expect(value.isImportingLocal, isFalse);
    expect(value.isScanning, isTrue);
    value.cancelScan();
    gate.open();

    expect(await removing, isEmpty);
    expect(value.rawTracks.single.id, _saved.id);
    expect(value.favoriteIds, {_saved.id});
    expect(value.isRemovingImportedLocalTracks, isFalse);
    expect(value.errorMessage, isNull);
    expect(await value.removeImportedLocalTracks([_saved.id]), {_saved.id});
    expect(value.rawTracks, isEmpty);
  });

  test(
    'a first-notification cancellation prevents repository removal',
    () async {
      await seedWithLinks([_saved]);
      final repo = repository();
      final value = controller(repo);
      var cancelled = false;
      value.addListener(() {
        if (value.isRemovingImportedLocalTracks && !cancelled) {
          cancelled = true;
          value.cancelScan();
        }
      });

      expect(await value.removeImportedLocalTracks([_saved.id]), isEmpty);
      expect(cancelled, isTrue);
      expect(repo.selections, isEmpty);
      expect((await database.getAllTracks()).single.id, _saved.id);
      expect(value.isRemovingImportedLocalTracks, isFalse);
    },
  );

  test(
    'close cancels and drains the actual repository task before completing',
    () async {
      await seedWithLinks([_saved]);
      final repo = repository();
      final gate = _Gate();
      repo.beforeRemove = gate;
      final value = controller(repo);
      await value.initialize();
      var notifications = 0;
      value.addListener(() => notifications++);

      final removing = value.removeImportedLocalTracks([_saved.id]);
      await gate.entered.future;
      var closed = false;
      final closing = value.close().then((_) => closed = true);
      final atClose = notifications;
      await Future<void>.delayed(Duration.zero);
      expect(closed, isFalse);
      gate.open();

      expect(await removing, isEmpty);
      await closing;
      expect(closed, isTrue);
      expect(notifications, atClose);
      expect((await database.getAllTracks()).single.id, _saved.id);
    },
  );

  test('synchronous close from the first removal notification is safe and revokes the registered task', () async {
    await seedWithLinks([_saved]);
    final repo = repository();
    final value = controller(repo);
    Future<void>? closing;
    value.addListener(() {
      if (value.isRemovingImportedLocalTracks) closing ??= value.close();
    });

    expect(await value.removeImportedLocalTracks([_saved.id]), isEmpty);
    await closing;

    expect(closing, isNotNull);
    expect(repo.selections, isEmpty);
    expect((await database.getAllTracks()).single.id, _saved.id);
  });

  test('close from loading notification waits for startup before cancelling removal', () async {
    await seedWithLinks([_saved]);
    final repo = repository();
    final read = _Gate();
    repo.nextSourceLoad = read;
    final value = controller(repo);
    final restoration = value.restoreLocalSources();
    await read.entered.future;
    Future<void>? closing;
    var closed = false;
    value.addListener(() {
      if (value.isLoading) closing ??= value.close().then((_) => closed = true);
    });

    final removing = value.removeImportedLocalTracks([_saved.id]);
    await Future<void>.delayed(Duration.zero);
    expect(closed, isFalse);
    read.open();

    expect(await removing, isEmpty);
    await restoration;
    await closing;
    expect(closed, isTrue);
    expect(repo.selections, isEmpty);
  });

  for (final closing in [false, true]) {
    test(
      '${closing ? 'close' : 'cancellation'} after commit still reports the actual removed IDs',
      () async {
        await seedWithLinks([_saved]);
        final repo = repository();
        final committed = _Gate();
        repo.afterRemove = committed;
        final value = controller(repo);
        await value.initialize();

        final removing = value.removeImportedLocalTracks([_saved.id]);
        await committed.entered.future;
        expect(await database.getAllTracks(), isEmpty);
        Future<void>? closed;
        if (closing) {
          closed = value.close();
        } else {
          value.cancelScan();
        }
        committed.open();

        expect(await removing, {_saved.id});
        await closed;
        if (!closing) {
          expect(value.rawTracks, isEmpty);
          expect(value.favoriteIds, isEmpty);
          expect(value.playlists.single.trackIds, isEmpty);
        }
      },
    );
  }

  test('a projection failure preserves the committed result and reports safe refresh guidance', () async {
    await seedWithLinks([_saved]);
    final repo = repository();
    final value = controller(repo);
    await value.initialize();
    repo.failNextLoad = true;

    final removed = await value.removeImportedLocalTracks([_saved.id]);

    expect(removed, {_saved.id});
    expect(await database.getAllTracks(), isEmpty);
    expect(value.errorMessage, '本地导入已移除，但曲库刷新失败，请重新打开曲库');
    expect(value.errorMessage, isNot(contains('private')));
    expect(value.isRemovingImportedLocalTracks, isFalse);
  });

  test('repository failures never return false success and later attempts remain usable', () async {
    await seedWithLinks([_saved]);
    final repo = repository();
    final value = controller(repo);
    await value.initialize();
    repo.failRemoval = true;

    await expectLater(
      value.removeImportedLocalTracks([_saved.id]),
      throwsA(
        isA<StateError>().having(
          (error) => error.message,
          'message',
          '移除本地导入失败，请重试',
        ),
      ),
    );
    expect(value.errorMessage, '移除本地导入失败，请重试');
    expect(value.errorMessage, isNot(contains('private')));
    expect(value.rawTracks.single.id, _saved.id);
    expect(value.isRemovingImportedLocalTracks, isFalse);
    expect(value.isScanning, isFalse);
    repo.failRemoval = false;

    expect(await value.removeImportedLocalTracks([_saved.id]), {_saved.id});
    expect(value.errorMessage, isNull);
  });

  test(
    'empty and post-close selections do not invoke repository work',
    () async {
      await seedWithLinks([_saved]);
      final repo = repository();
      final value = controller(repo);

      expect(await value.removeImportedLocalTracks([]), isEmpty);
      await value.close();
      expect(await value.removeImportedLocalTracks([_saved.id]), isEmpty);
      expect(repo.selections, isEmpty);
      expect((await database.getAllTracks()).single.id, _saved.id);
    },
  );

  test('an unavailable repository reports a safe failure instead of pretending to remove', () async {
    final value = controller();
    await expectLater(
      value.removeImportedLocalTracks([_saved.id]),
      throwsA(
        isA<StateError>().having(
          (error) => error.message,
          'message',
          '此会话无法移除本地导入，请重新打开曲库后重试',
        ),
      ),
    );
    expect(value.errorMessage, '此会话无法移除本地导入，请重新打开曲库后重试');
  });
}
