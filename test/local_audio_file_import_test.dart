import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:tuneberth/core/auth/auth_session.dart';
import 'package:tuneberth/core/auth/token_store.dart';
import 'package:tuneberth/core/network/open115_client.dart';
import 'package:tuneberth/core/network/open115_gateway.dart';
import 'package:tuneberth/core/storage/music_database.dart';
import 'package:tuneberth/features/library/data/local_audio_file_import.dart';
import 'package:tuneberth/features/library/data/local_content_hasher.dart';
import 'package:tuneberth/features/library/data/local_library_scanner.dart';
import 'package:tuneberth/features/library/data/local_metadata_reader.dart';
import 'package:tuneberth/features/library/data/tuneberth_library_repository.dart';
import 'package:tuneberth/features/library/domain/library_catalog_snapshot.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/library/presentation/library_controller.dart';

void main() {
  late Directory directory;
  late MusicDatabase database;
  late Open115Client client;
  late AuthSession auth;
  late Open115Gateway gateway;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('tuneberth_file_import_');
    database = await MusicDatabase.openInMemory();
    client = Open115Client();
    auth = AuthSession(tokenStore: InMemoryTokenStore(), client: client);
    gateway = Open115Gateway(authSession: auth, client: client);
  });

  tearDown(() async {
    auth.dispose();
    client.dispose();
    await database.close();
    await directory.delete(recursive: true);
  });

  Future<File> audio(String name, {String? title}) async {
    final file = File(p.normalize(p.join(directory.path, name)));
    await file.parent.create(recursive: true);
    return file.writeAsBytes(
      _flacMetadata(title ?? p.basenameWithoutExtension(name)),
    );
  }

  TuneberthLibraryRepository repository({LocalLibraryScanner? scanner}) =>
      TuneberthLibraryRepository(
        database: database,
        cloudGateway: gateway,
        localScanner:
            scanner ??
            LocalLibraryScanner(metadataReader: LocalMetadataReader()),
      );

  test(
    'explicit files preserve order and never import sibling audio',
    () async {
      final first = await audio(
        'album/First.flac',
        title: 'First tagged title',
      );
      final second = await audio(
        'album/Second.flac',
        title: 'Second tagged title',
      );
      await audio('album/Not selected.flac');
      await audio('album/child/Also not selected.flac');
      final repo = repository();

      final result = await repo.importLocalFiles([second.path, first.path]);

      expect(result.tracks.map((track) => track.title), [
        'Second tagged title',
        'First tagged title',
      ]);
      expect(result.tracks.map((track) => track.id), [
        LocalLibraryScanner.stableIdForPath(second.path),
        LocalLibraryScanner.stableIdForPath(first.path),
      ]);
      expect(result.importedCount, 2);
      expect(result.failedCount, 0);
      expect(result.selectedCount, 2);
      expect(result.tracks.every(LocalAudioFileImport.isStandalone), isTrue);
      expect(result.tracks.every((track) => track.metadataLoaded), isTrue);
      expect(result.tracks.first.artist, 'Fixture performer');
      expect(result.tracks.first.albumArtist, 'Various Artists');
      expect(
        result.tracks.first.sha1,
        sha1.convert(await second.readAsBytes()).toString(),
      );
      expect(result.tracks.first.fileModifiedMicros, greaterThan(0));
      expect(
        (await database.getAllTracks()).map((track) => track.id),
        unorderedEquals(result.tracks.map((track) => track.id)),
      );
      expect(() => result.tracks.clear(), throwsUnsupportedError);
    },
  );

  test(
    'file URI and normalized duplicate paths count once in selection order',
    () async {
      final first = await audio('First.flac');
      final second = await audio('Second.flac');
      final result = await repository().importLocalFiles([
        second.uri.toString(),
        first.path,
        p.join(first.parent.path, '.', first.uri.pathSegments.last),
        second.path,
        if (Platform.isWindows) first.path.toUpperCase(),
      ]);

      expect(result.tracks.map((track) => track.filePath), [
        second.path,
        first.path,
      ]);
      expect(result.duplicateCount, Platform.isWindows ? 3 : 2);
      expect(result.skippedCount, result.duplicateCount);
      expect(result.selectedCount, Platform.isWindows ? 5 : 4);
      expect(await database.getAllTracks(), hasLength(2));
    },
  );

  test(
    'partial failures are classified without exposing private path exceptions',
    () async {
      final good = await audio('private/Good.flac');
      final changed = await audio('private/Changed.flac');
      final denied = await audio('private/Denied.flac');
      final broken = await audio('private/Broken.flac');
      final managed = await audio('managed/Saved.flac');
      final repo = repository(
        scanner: LocalLibraryScanner(
          metadataReader: _SelectiveReader(),
          excludedDirectories: () => [managed.parent.path],
        ),
      );

      final result = await repo.importLocalFiles([
        good.path,
        p.join(directory.path, 'Missing.flac'),
        changed.path,
        denied.path,
        broken.path,
        p.join(directory.path, 'notes.txt'),
        managed.path,
        good.path,
        'https://invalid.example/private.flac?token=private',
      ]);

      expect(result.tracks.single.filePath, good.path);
      expect(result.unavailableCount, 2);
      expect(result.changedCount, 1);
      expect(result.errorCount, 1);
      expect(result.unsupportedCount, 2);
      expect(result.excludedCount, 1);
      expect(result.duplicateCount, 1);
      expect(result.failedCount, 4);
      expect(result.skippedCount, 2);
      expect(result.selectedCount, 9);
      expect(result.message, contains('发生变化'));
      for (final secret in [
        directory.path,
        'private/',
        'Access denied',
        'token=',
        'Broken.flac',
      ]) {
        expect(result.message, isNot(contains(secret)));
      }
      expect(
        (await database.getAllTracks()).single.id,
        result.tracks.single.id,
      );
    },
  );

  test(
    'managed directory exclusion also follows a selected file symlink',
    () async {
      final managed = await audio('managed/Offline.flac');
      final link = Link(p.join(directory.path, 'Selected.flac'));
      await link.create(managed.path);
      final result = await repository(
        scanner: LocalLibraryScanner(
          metadataReader: LocalMetadataReader(),
          excludedDirectories: () => [managed.parent.path],
        ),
      ).importLocalFiles([link.path]);

      expect(result.excludedCount, 1);
      expect(result.tracks, isEmpty);
      expect(await database.getAllTracks(), isEmpty);
    },
    skip: Platform.isWindows
        ? 'Windows symlink creation requires optional privileges'
        : false,
  );

  test(
    'unchanged file imports reuse streaming hash and refresh cached metadata',
    () async {
      final file = await audio('Song.flac');
      final hasher = _CountingHasher();
      final reader = _CountingReader();
      final repo = repository(
        scanner: LocalLibraryScanner(
          metadataReader: reader,
          contentHasher: hasher,
        ),
      );
      final first = (await repo.importLocalFiles([file.path])).tracks.single;
      await database.setFavorite(first.id, true);

      final second = (await repo.importLocalFiles([file.path])).tracks.single;

      expect(second.id, first.id);
      expect(second.sha1, sha1.convert(await file.readAsBytes()).toString());
      expect(hasher.calls, 1);
      expect(reader.fullReads, 1);
      expect(reader.refreshes, 1);
      expect(await database.getFavoriteIds(), {first.id});
    },
  );

  test('changing a selected file replaces its fingerprint but keeps its ID and links', () async {
    final file = await audio('Song.flac', title: 'Before');
    final hasher = _CountingHasher();
    final repo = repository(
      scanner: LocalLibraryScanner(
        metadataReader: LocalMetadataReader(),
        contentHasher: hasher,
      ),
    );
    final before = (await repo.importLocalFiles([file.path])).tracks.single;
    await database.setFavorite(before.id, true);
    await file.writeAsBytes(_flacMetadata('Changed longer title'));

    final after = (await repo.importLocalFiles([file.path])).tracks.single;

    expect(after.title, 'Changed longer title');
    expect(after.sha1, isNot(before.sha1));
    expect(after.id, before.id);
    expect(hasher.calls, 2);
    expect(await database.getFavoriteIds(), {before.id});
  });

  test(
    'folder overlap and removal retain standalone membership and saved links',
    () async {
      final selected = await audio('folder/Selected.flac');
      final folderOnly = await audio('folder/Folder only.flac');
      final repo = repository();
      await repo.syncLocalFolders([selected.parent.path]);
      final imported = (await repo.importLocalFiles([selected.path]))
          .tracks
          .single;
      final id = imported.id;
      await database.setFavorite(id, true);
      final playlist = await database.createPlaylist('Saved');
      await database.addTrackToPlaylist(playlist, id);
      await database.recordPlayback(
        id,
        positionMs: 42000,
        incrementPlayCount: true,
      );

      await repo.syncLocalFolders([selected.parent.path, directory.path]);
      expect((await database.getTrackById(id))?.sourceId, imported.sourceId);
      expect(await database.getAllTracks(), hasLength(2));
      expect(
        await database.getTrackById(
          LocalLibraryScanner.stableIdForPath(folderOnly.path),
        ),
        isNotNull,
      );
      await repo.syncLocalFolders([]);

      expect((await database.getAllTracks()).single.id, id);
      expect(await database.getFavoriteIds(), {id});
      expect((await database.getPlaylists()).single.trackIds, [id]);
      expect(await database.getLastPositionMs(id), 42000);
      expect((await database.getRecentHistory()).single.playCount, 1);
    },
  );

  test(
    'retaining another folder removes only that folder snapshot membership',
    () async {
      final selected = await audio('removed/Selected.flac');
      final removed = await audio('removed/Folder only.flac');
      final retained = await audio('retained/Still indexed.flac');
      final repo = repository();
      await repo.syncLocalFolders([selected.parent.path, retained.parent.path]);
      final imported = (await repo.importLocalFiles([selected.path]))
          .tracks
          .single;

      await repo.syncLocalFolders([retained.parent.path]);

      expect(
        (await database.getAllTracks()).map((track) => track.id),
        unorderedEquals([
          imported.id,
          LocalLibraryScanner.stableIdForPath(retained.path),
        ]),
      );
      expect(
        await database.getTrackById(
          LocalLibraryScanner.stableIdForPath(removed.path),
        ),
        isNull,
      );
    },
  );

  test('standalone tracks and collection links survive database reopen and empty folder sync', () async {
    await database.close();
    final databasePath = p.join(directory.path, 'library.db');
    database = await MusicDatabase.open(customPath: databasePath);
    final file = await audio('Song.flac');
    final imported = (await repository().importLocalFiles([file.path]))
        .tracks
        .single;
    await database.setFavorite(imported.id, true);
    final playlist = await database.createPlaylist('After restart');
    await database.addTrackToPlaylist(playlist, imported.id);
    await database.recordPlayback(
      imported.id,
      positionMs: 12000,
      incrementPlayCount: true,
    );
    await database.close();
    database = await MusicDatabase.open(customPath: databasePath);
    final controller = LibraryController(
      authSession: auth,
      repository: repository(),
    );
    addTearDown(controller.close);

    await controller.initialize();
    await controller.syncLocal();

    expect(controller.rawTracks.single.id, imported.id);
    expect(controller.favoriteIds, {imported.id});
    expect(controller.playlists.single.trackIds, [imported.id]);
    expect(await database.getLastPositionMs(imported.id), 12000);
    expect((await database.getRecentHistory()).single.playCount, 1);
    expect(
      LocalAudioFileImport.isStandalone(controller.rawTracks.single),
      isTrue,
    );
  });

  test('legacy path identity import migrates all collection links', () async {
    final file = await audio('Song.flac');
    const legacyId = 'local:old-path-identity';
    await database.upsertTracks([
      MusicTrack(
        id: legacyId,
        sourceId: file.parent.path,
        sourceType: MusicSourceType.local,
        title: 'Old',
        filePath: file.path,
      ),
    ]);
    await database.setFavorite(legacyId, true);
    final playlist = await database.createPlaylist('Legacy');
    await database.addTrackToPlaylist(playlist, legacyId);
    await database.recordPlayback(
      legacyId,
      positionMs: 15000,
      incrementPlayCount: true,
    );

    final imported = (await repository().importLocalFiles([file.path]))
        .tracks
        .single;

    expect(imported.id, LocalLibraryScanner.stableIdForPath(file.path));
    expect(await database.getTrackById(legacyId), isNull);
    expect(await database.getFavoriteIds(), {imported.id});
    expect((await database.getPlaylists()).single.trackIds, [imported.id]);
    expect(await database.getLastPositionMs(imported.id), 15000);
  });

  test(
    'relative legacy paths migrate to the same absolute selection identity',
    () async {
      final file = await audio('Relative.flac');
      final relative = p.relative(file.path);
      const legacyId = 'local:relative-legacy-id';
      await database.upsertTracks([
        MusicTrack(
          id: legacyId,
          sourceId: p.dirname(relative),
          sourceType: MusicSourceType.local,
          title: 'Relative',
          filePath: relative,
        ),
      ]);
      await database.setFavorite(legacyId, true);

      final imported = (await repository().importLocalFiles([file.path]))
          .tracks
          .single;

      expect(await database.getTrackById(legacyId), isNull);
      expect(await database.getAllTracks(), hasLength(1));
      expect(await database.getFavoriteIds(), {imported.id});
    },
  );

  test(
    'legacy ID collision keeps unrelated file links with their original path',
    () async {
      final original = await audio('Original.flac');
      final selected = await audio('Selected.flac');
      final selectedId = LocalLibraryScanner.stableIdForPath(selected.path);
      final originalId = LocalLibraryScanner.stableIdForPath(original.path);
      await database.upsertTracks([
        MusicTrack(
          id: selectedId,
          sourceId: original.parent.path,
          sourceType: MusicSourceType.local,
          title: 'Original',
          filePath: original.path,
        ),
      ]);
      await database.setFavorite(selectedId, true);
      await database.recordPlayback(selectedId, positionMs: 22000);

      final result = await repository().importLocalFiles([selected.path]);

      expect(result.tracks.single.id, selectedId);
      expect(await database.getAllTracks(), hasLength(2));
      expect(
        (await database.getTrackById(originalId))?.filePath,
        original.path,
      );
      expect(await database.getFavoriteIds(), {originalId});
      expect(await database.getLastPositionMs(originalId), 22000);
      expect(await database.getLastPositionMs(selectedId), 0);
    },
  );

  test(
    'folder scan finishing first cannot overwrite a queued file import',
    () async {
      final folderFile = await audio('folder/Indexed.flac');
      final selected = await audio('outside/Selected.flac');
      final scanner = _GatedScanner(gateFolders: true);
      addTearDown(scanner.releaseIfNeeded);
      final repo = repository(scanner: scanner);
      final scanning = repo.syncLocalFolders([folderFile.parent.path]);
      await scanner.started.future;
      var imported = false;
      final importing = repo.importLocalFiles([selected.path]).then((result) {
        imported = true;
        return result;
      });
      await Future<void>.delayed(Duration.zero);
      expect(imported, isFalse);
      expect(scanner.fileSelections, 0);

      scanner.release.complete();
      await scanning;
      final result = await importing;
      expect(result.tracks.single.filePath, selected.path);
      expect(await database.getAllTracks(), hasLength(2));
      await repo.syncLocalFolders([]);
      expect((await database.getAllTracks()).single.filePath, selected.path);
    },
  );

  test(
    'folder removal queued during import reads the committed standalone row',
    () async {
      final file = await audio('Selected.flac');
      final scanner = _GatedScanner();
      addTearDown(scanner.releaseIfNeeded);
      final repo = repository(scanner: scanner);
      final importing = repo.importLocalFiles([file.path]);
      await scanner.started.future;
      final scanning = repo.syncLocalFolders([]);
      scanner.release.complete();

      final result = await importing;
      await scanning;

      expect(
        (await database.getAllTracks()).single.id,
        result.tracks.single.id,
      );
    },
  );

  test('a failed folder operation does not break the queued import', () async {
    final file = await audio('Selected.flac');
    final repo = repository();
    final failure = expectLater(
      repo.syncLocalFolders([p.join(directory.path, 'missing')]),
      throwsA(isA<FileSystemException>()),
    );
    final importing = repo.importLocalFiles([file.path]);

    await failure;
    expect((await importing).tracks.single.filePath, file.path);
  });

  test(
    'cancellation discards staged imports and preserves the previous library',
    () async {
      final first = await audio('First.flac');
      final second = await audio('Second.flac');
      final saved = await audio('Saved.flac');
      final old = (await repository().importLocalFiles([saved.path]))
          .tracks
          .single;
      await database.setFavorite(old.id, true);
      var cancelled = false;
      final reader = _CountingReader(
        onRead: (file) {
          if (p.basename(file.path) == 'Second.flac') cancelled = true;
        },
      );

      final result =
          await repository(scanner: LocalLibraryScanner(metadataReader: reader))
              .importLocalFiles([
                first.path,
                second.path,
              ], isCancelled: () => cancelled);

      expect(result.tracks, isEmpty);
      expect(result.cancelledCount, 2);
      expect((await database.getAllTracks()).single.id, old.id);
      expect(await database.getFavoriteIds(), {old.id});
    },
  );

  test('database failure never reports staged tracks or raw storage paths as saved', () async {
    final file = await audio('Private.flac');
    await database.close();

    final result = await repository().importLocalFiles([file.path]);

    expect(result.tracks, isEmpty);
    expect(result.failedCount, 1);
    expect(result.message, isNot(contains(directory.path)));
  });

  const document = MusicTrack(
    id: 'local:saf:durable-document',
    sourceId: 'content://provider/tree/music',
    sourceType: MusicSourceType.local,
    title: 'Document song',
    fileName: 'Document.flac',
    filePath: 'content://provider/document/music%3ADocument.flac',
    sha1: '1111111111111111111111111111111111111111',
    metadataLoaded: true,
  );

  test('durable document imports preserve order, deduplicate document IDs and survive folder removal', () async {
    final second = document.copyWith(
      id: 'local:saf:second-document',
      title: 'Second',
      filePath: 'content://provider/document/music%3ASecond.flac',
    );
    final alias = document.copyWith(
      filePath: 'content://provider/tree/music/document/music%3ADocument.flac',
    );
    final repo = repository();

    final result = await repo.importLocalTracks([second, document, alias]);
    await repo.syncLocalFolders([]);

    expect(result.tracks.map((track) => track.id), [second.id, document.id]);
    expect(result.duplicateCount, 1);
    expect(result.tracks.every(LocalAudioFileImport.isStandalone), isTrue);
    expect(
      (await database.getAllTracks()).map((track) => track.id),
      unorderedEquals([document.id, second.id]),
    );
  });

  test('extensionless durable documents require a supported trusted extension hint', () async {
    final supported = document.copyWith(
      id: 'local:saf:extension-hint',
      fileName: '没有扩展名',
      extension: 'flac',
      filePath: 'content://provider/document/extension-hint',
    );
    final unknown = supported.copyWith(
      id: 'local:saf:unknown-hint',
      extension: 'unknown',
      filePath: 'content://provider/document/unknown-hint',
    );
    final missing = supported.copyWith(
      id: 'local:saf:missing-hint',
      extension: '',
      filePath: 'content://provider/document/missing-hint',
    );

    final result = await repository().importLocalTracks([
      supported,
      unknown,
      missing,
    ]);

    expect(result.importedCount, 1);
    expect(result.unsupportedCount, 2);
    expect(result.failedCount, 0);
    expect(result.selectedCount, 3);
    expect(result.tracks.single.id, supported.id);
    expect(result.tracks.single.fileName, '没有扩展名');
    expect(result.tracks.single.extension, 'flac');
    expect(result.tracks.single.filePath, supported.filePath);
    final saved = (await database.getAllTracks()).single;
    expect(saved.id, supported.id);
    expect(saved.fileName, '没有扩展名');
    expect(saved.extension, 'flac');
    expect(LocalAudioFileImport.isStandalone(saved), isTrue);
  });

  test(
    'filesystem metadata imports still revalidate and exclude managed files',
    () async {
      final selected = await audio('Selected.flac', title: 'Actual tags');
      final managed = await audio('managed/Offline.flac');
      final result =
          await repository(
            scanner: LocalLibraryScanner(
              metadataReader: LocalMetadataReader(),
              excludedDirectories: () => [managed.parent.path],
            ),
          ).importLocalTracks([
            document.copyWith(
              id: 'local:untrusted',
              title: 'Unverified',
              filePath: selected.path,
            ),
            document.copyWith(id: 'local:managed', filePath: managed.path),
          ]);

      expect(
        result.tracks.single.id,
        LocalLibraryScanner.stableIdForPath(selected.path),
      );
      expect(result.tracks.single.title, 'Actual tags');
      expect(result.excludedCount, 1);
    },
  );

  for (final rejected in [
    document.copyWith(sourceType: MusicSourceType.cloud115),
    document.copyWith(sourceType: MusicSourceType.offline),
    document.copyWith(isTemporary: true),
  ]) {
    test(
      'rejects non-durable or non-local tracks (${rejected.sourceType}, temporary=${rejected.isTemporary})',
      () async {
        final repo = repository();
        final controller = LibraryController(
          authSession: auth,
          repository: repo,
        );
        addTearDown(controller.close);

        await expectLater(
          repo.importLocalTracks([document, rejected]),
          throwsArgumentError,
        );
        await expectLater(
          controller.importLocalTracks([rejected]),
          throwsArgumentError,
        );
        expect(
          () => LocalAudioFileImport.standalone(rejected),
          throwsArgumentError,
        );
        expect(await database.getAllTracks(), isEmpty);
      },
    );
  }

  test('controller imports wait for the same startup cache load', () async {
    final file = await audio('Selected.flac');
    final repo = _GatedReadRepository(database: database, gateway: gateway);
    final controller = LibraryController(authSession: auth, repository: repo);
    addTearDown(() async {
      repo.releaseIfNeeded();
      await controller.close();
    });
    repo.holdNextLoad = true;
    final initialization = controller.initialize();
    expect(identical(initialization, controller.initialize()), isTrue);
    await repo.loadStarted.future;
    final importing = controller.importLocalFiles([file.path]);
    await Future<void>.delayed(Duration.zero);
    expect(repo.importCalls, 0);

    repo.releaseLoad.complete();
    await initialization;
    final result = await importing;

    expect(repo.importCalls, 1);
    expect(controller.rawTracks.single.id, result.tracks.single.id);
    expect(controller.isImportingLocal, isFalse);
  });

  test(
    'a late older reload cannot overwrite the imported controller snapshot',
    () async {
      final file = await audio('Selected.flac');
      final repo = _GatedReadRepository(database: database, gateway: gateway);
      final controller = LibraryController(authSession: auth, repository: repo);
      addTearDown(() async {
        repo.releaseIfNeeded();
        await controller.close();
      });
      await controller.initialize();
      repo.holdNextLoad = true;
      final oldReload = controller.syncOfflineTracks([]);
      await repo.loadStarted.future;

      final result = await controller.importLocalFiles([file.path]);
      expect(controller.rawTracks.single.id, result.tracks.single.id);
      repo.releaseLoad.complete();
      await oldReload;

      expect(controller.rawTracks.single.id, result.tracks.single.id);
    },
  );

  test(
    'controller close waits for an active import and cancels its pending write',
    () async {
      final file = await audio('Selected.flac');
      final scanner = _GatedScanner();
      final controller = LibraryController(
        authSession: auth,
        repository: repository(scanner: scanner),
      );
      addTearDown(() async {
        scanner.releaseIfNeeded();
        await controller.close();
      });
      await controller.initialize();
      final importing = controller.importLocalFiles([file.path]);
      await scanner.started.future;
      var closed = false;
      final closing = controller.close().then((_) => closed = true);
      await Future<void>.delayed(Duration.zero);
      expect(closed, isFalse);

      scanner.release.complete();
      final result = await importing;
      await closing;

      expect(result.tracks, isEmpty);
      expect(result.cancelledCount, 1);
      expect(closed, isTrue);
      expect(await database.getAllTracks(), isEmpty);
    },
  );

  test(
    'close from the first import notification still awaits the registered task',
    () async {
      final file = await audio('Selected.flac');
      final controller = LibraryController(
        authSession: auth,
        repository: repository(),
      );
      Future<void>? closing;
      controller.addListener(() {
        if (controller.isImportingLocal) closing ??= controller.close();
      });

      final result = await controller.importLocalFiles([file.path]);
      await closing;

      expect(closing, isNotNull);
      expect(result.cancelledCount, 1);
      expect(await database.getAllTracks(), isEmpty);
    },
  );

  test('a controller projection read failure preserves a successfully committed result', () async {
    final file = await audio('Selected.flac');
    final repo = _GatedReadRepository(database: database, gateway: gateway);
    final controller = LibraryController(authSession: auth, repository: repo);
    addTearDown(controller.close);
    await controller.initialize();
    repo.failNextLoad = true;

    final result = await controller.importLocalFiles([file.path]);

    expect(result.tracks.single.filePath, file.path);
    expect(result.failedCount, 0);
    expect((await database.getAllTracks()).single.id, result.tracks.single.id);
    expect(controller.errorMessage, contains('已保存'));
    expect(controller.errorMessage, isNot(contains(directory.path)));
  });

  test(
    'close from the initial loading notification waits for the startup read',
    () async {
      final repo = _GatedReadRepository(database: database, gateway: gateway);
      final controller = LibraryController(authSession: auth, repository: repo);
      addTearDown(() async {
        repo.releaseIfNeeded();
        await controller.close();
      });
      repo.holdNextSourceLoad = true;
      final restoration = controller.restoreLocalSources();
      await repo.sourceLoadStarted.future;
      var closed = false;
      Future<void>? closing;
      controller.addListener(() {
        if (controller.isLoading) {
          closing ??= controller.close().then((_) => closed = true);
        }
      });

      final initialization = controller.initialize();
      await Future<void>.delayed(Duration.zero);
      expect(closed, isFalse);
      repo.releaseIfNeeded();
      await initialization;
      await restoration;
      await closing;

      expect(closed, isTrue);
    },
  );

  test(
    'close from nested notifications revokes imports and disposes safely once',
    () async {
      final file = await audio('Selected.flac');
      final controller = LibraryController(
        authSession: auth,
        repository: repository(),
      );
      addTearDown(controller.close);
      var nested = false;
      var notifications = 0;
      Future<void>? closing;
      controller.addListener(() {
        if (!nested) {
          nested = true;
          controller.setSearchQuery('nested');
        }
      });
      controller.addListener(() {
        notifications++;
        closing ??= controller.close();
      });

      controller.setSearchQuery('outer');
      await closing;
      final result = await controller.importLocalFiles([file.path]);
      final before = notifications;
      controller.notifyListeners();
      controller.dispose();
      await controller.close();

      expect(closing, isNotNull);
      expect(nested, isTrue);
      expect(notifications, before);
      expect(result.cancelledCount, 1);
      expect(result.tracks, isEmpty);
      expect(await database.getAllTracks(), isEmpty);
    },
  );
}

class _SelectiveReader extends LocalMetadataReader {
  @override
  Future<MusicTrack> readTrack({
    required File file,
    required String stableId,
    required String sourceId,
    required int fileSize,
    required int modifiedAt,
    String sha1Digest = '',
  }) async {
    if (p.basename(file.path) == 'Denied.flac') {
      throw FileSystemException('Access denied at ${file.path}', file.path);
    }
    if (p.basename(file.path) == 'Broken.flac') {
      throw StateError('Private parser failure at ${file.path}');
    }
    final track = await super.readTrack(
      file: file,
      stableId: stableId,
      sourceId: sourceId,
      fileSize: fileSize,
      modifiedAt: modifiedAt,
      sha1Digest: sha1Digest,
    );
    if (p.basename(file.path) == 'Changed.flac') {
      await file.writeAsBytes([0], mode: FileMode.append);
    }
    return track;
  }
}

class _CountingHasher extends LocalContentHasher {
  _CountingHasher() : super(chunkSize: 4);
  int calls = 0;

  @override
  Future<String> hashFile(File file, {void Function()? checkCancelled}) {
    calls++;
    return super.hashFile(file, checkCancelled: checkCancelled);
  }
}

class _CountingReader extends LocalMetadataReader {
  _CountingReader({this.onRead});
  final void Function(File)? onRead;
  int fullReads = 0;
  int refreshes = 0;

  @override
  Future<MusicTrack> readTrack({
    required File file,
    required String stableId,
    required String sourceId,
    required int fileSize,
    required int modifiedAt,
    String sha1Digest = '',
  }) async {
    fullReads++;
    final track = await super.readTrack(
      file: file,
      stableId: stableId,
      sourceId: sourceId,
      fileSize: fileSize,
      modifiedAt: modifiedAt,
      sha1Digest: sha1Digest,
    );
    onRead?.call(file);
    return track;
  }

  @override
  Future<MusicTrack> refreshLyrics({
    required File file,
    required MusicTrack cached,
  }) {
    refreshes++;
    return super.refreshLyrics(file: file, cached: cached);
  }
}

class _GatedScanner extends LocalLibraryScanner {
  _GatedScanner({this.gateFolders = false})
    : super(metadataReader: LocalMetadataReader());
  final bool gateFolders;
  final started = Completer<void>();
  final release = Completer<void>();
  int fileSelections = 0;

  void releaseIfNeeded() {
    if (!release.isCompleted) release.complete();
  }

  @override
  Future<List<MusicTrack>> scanFolders(
    List<String> folders, {
    Map<String, MusicTrack> existingById = const {},
    void Function(int scannedFiles, int totalFound)? onProgress,
    bool Function()? isCancelled,
  }) async {
    if (gateFolders && !started.isCompleted) {
      started.complete();
      await release.future;
    }
    return super.scanFolders(
      folders,
      existingById: existingById,
      onProgress: onProgress,
      isCancelled: isCancelled,
    );
  }

  @override
  Future<LocalAudioImportResult> scanFiles(
    List<String> paths, {
    Map<String, MusicTrack> existingById = const {},
    bool Function()? isCancelled,
  }) async {
    fileSelections++;
    if (!gateFolders && !started.isCompleted) {
      started.complete();
      await release.future;
    }
    return super.scanFiles(
      paths,
      existingById: existingById,
      isCancelled: isCancelled,
    );
  }
}

class _GatedReadRepository extends TuneberthLibraryRepository {
  _GatedReadRepository({
    required super.database,
    required Open115Gateway gateway,
  }) : super(
         cloudGateway: gateway,
         localScanner: LocalLibraryScanner(
           metadataReader: LocalMetadataReader(),
         ),
       );
  bool holdNextLoad = false;
  bool holdNextSourceLoad = false;
  bool failNextLoad = false;
  final loadStarted = Completer<void>();
  final releaseLoad = Completer<void>();
  final sourceLoadStarted = Completer<void>();
  final releaseSourceLoad = Completer<void>();
  int importCalls = 0;

  void releaseIfNeeded() {
    if (!releaseLoad.isCompleted) releaseLoad.complete();
    if (!releaseSourceLoad.isCompleted) releaseSourceLoad.complete();
  }

  @override
  Future<List<String>> initializeLocalSources(
    List<String> fallbackRoots,
  ) async {
    final roots = await super.initializeLocalSources(fallbackRoots);
    if (holdNextSourceLoad) {
      holdNextSourceLoad = false;
      sourceLoadStarted.complete();
      await releaseSourceLoad.future;
    }
    return roots;
  }

  @override
  Future<LibraryCatalogSnapshot> loadCatalogSnapshot() async {
    if (failNextLoad) {
      failNextLoad = false;
      throw FileSystemException('Private storage read failure');
    }
    final snapshot = await super.loadCatalogSnapshot();
    if (holdNextLoad) {
      holdNextLoad = false;
      loadStarted.complete();
      await releaseLoad.future;
    }
    return snapshot;
  }

  @override
  Future<LocalAudioImportResult> importLocalFiles(
    List<String> paths, {
    bool Function()? isCancelled,
  }) {
    importCalls++;
    return super.importLocalFiles(paths, isCancelled: isCancelled);
  }
}

// Real STREAMINFO/Vorbis tags exercise the production metadata reader without
// starting an audio device or requiring a native decoder.
List<int> _flacMetadata(String title) {
  final streamInfo = Uint8List(34);
  ByteData.sublistView(streamInfo)
      .setUint64(10, (44100 << 44) | (1 << 41) | (15 << 36) | 441000);
  final vendor = utf8.encode('Tuneberth import tests');
  final comments = [
    'TITLE=$title',
    'ARTIST=Fixture performer',
    'ALBUM=Fixture album',
    'ALBUMARTIST=Various Artists',
  ].map(utf8.encode).toList();
  final vorbis = BytesBuilder();
  void uint32(int value) => vorbis.add(
    (ByteData(4)..setUint32(0, value, Endian.little)).buffer.asUint8List(),
  );
  uint32(vendor.length);
  vorbis.add(vendor);
  uint32(comments.length);
  for (final comment in comments) {
    uint32(comment.length);
    vorbis.add(comment);
  }
  final block = vorbis.takeBytes();
  return [
    ...ascii.encode('fLaC'),
    0,
    0,
    0,
    34,
    ...streamInfo,
    0x84,
    (block.length >> 16) & 0xff,
    (block.length >> 8) & 0xff,
    block.length & 0xff,
    ...block,
  ];
}
