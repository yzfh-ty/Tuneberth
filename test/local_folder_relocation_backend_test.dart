import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:tuneberth/core/auth/auth_session.dart';
import 'package:tuneberth/core/auth/token_store.dart';
import 'package:tuneberth/core/network/open115_client.dart';
import 'package:tuneberth/core/network/open115_gateway.dart';
import 'package:tuneberth/core/storage/music_database.dart';
import 'package:tuneberth/features/library/data/local_content_hasher.dart';
import 'package:tuneberth/features/library/data/local_library_scanner.dart';
import 'package:tuneberth/features/library/data/local_metadata_reader.dart';
import 'package:tuneberth/features/library/data/tuneberth_library_repository.dart';
import 'package:tuneberth/features/library/domain/local_folder_relocation.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';

void main() {
  late Directory fixture;
  late Directory oldRoot;
  late Directory newRoot;
  late MusicDatabase database;
  late Database sql;
  late Open115Client client;
  late AuthSession auth;
  late Open115Gateway gateway;
  late TuneberthLibraryRepository repository;
  late List<MusicTrack> indexed;

  TuneberthLibraryRepository createRepository({
    LocalContentHasher hasher = const LocalContentHasher(),
    List<String> Function()? exclusions,
  }) => TuneberthLibraryRepository(
    database: database,
    cloudGateway: gateway,
    localScanner: LocalLibraryScanner(
      metadataReader: LocalMetadataReader(),
      contentHasher: hasher,
      excludedDirectories: exclusions,
    ),
  );

  Future<void> copyTree() async {
    await newRoot.create();
    await for (final entity in oldRoot.list(
      recursive: true,
      followLinks: false,
    )) {
      final destination = p.join(
        newRoot.path,
        p.relative(entity.path, from: oldRoot.path),
      );
      if (entity is Directory) {
        await Directory(destination).create(recursive: true);
      } else if (entity is File) {
        await File(destination).parent.create(recursive: true);
        await entity.copy(destination);
      }
    }
  }

  Future<LocalFolderRelocationPlan> prepare() =>
      repository.prepareLocalFolderRelocation(oldRoot.path, newRoot.path);

  Future<void> expectOriginalState() async {
    final state = await database.getLocalLibrarySnapshot();
    expect(state.roots, [oldRoot.path]);
    expect(
      state.tracks.map((track) => track.filePath),
      unorderedEquals(indexed.map((track) => track.filePath)),
    );
    expect(await database.getFavoriteIds(), {indexed.first.id});
    expect(
      (await database.getPlaylists()).single.trackIds,
      indexed.map((track) => track.id).toList(),
    );
    expect(await database.getLastPositionMs(indexed.first.id), 23000);
  }

  setUp(() async {
    final temp = await Directory.systemTemp.createTemp(
      'tuneberth-relocation-backend-',
    );
    fixture = Directory(await temp.resolveSymbolicLinks());
    oldRoot = await Directory(p.join(fixture.path, '旧目录')).create();
    newRoot = Directory(p.join(fixture.path, '新目录'));
    await File(p.join(oldRoot.path, 'A.wav')).writeAsBytes([1, 2, 3]);
    await Directory(p.join(oldRoot.path, '专辑')).create();
    await File(p.join(oldRoot.path, '专辑', 'B.wav')).writeAsBytes([4, 5, 6, 7]);
    final path = p.join(fixture.path, 'library.db');
    database = await MusicDatabase.open(customPath: path);
    sql = await databaseFactoryFfi.openDatabase(
      path,
      options: OpenDatabaseOptions(singleInstance: false),
    );
    client = Open115Client();
    auth = AuthSession(tokenStore: InMemoryTokenStore(), client: client);
    gateway = Open115Gateway(authSession: auth, client: client);
    repository = createRepository();
    await repository.initializeLocalSources([oldRoot.path]);
    indexed = await repository.syncLocalFolders([oldRoot.path]);
    await database.setFavorite(indexed.first.id, true);
    await database.createPlaylistWithTracks(
      '原顺序',
      indexed.map((track) => track.id).toList(),
    );
    await database.recordPlayback(
      indexed.first.id,
      positionMs: 23000,
      incrementPlayCount: true,
    );
    await copyTree();
  });

  tearDown(() async {
    auth.dispose();
    client.dispose();
    await sql.close();
    await database.close();
    await fixture.delete(recursive: true);
  });

  test(
    'preparing is immutable and does not change files, catalog or revision',
    () async {
      final before = await database.getLocalLibrarySnapshot();
      final plan = await prepare();
      expect(plan.trackCount, 2);
      expect(plan.expectedRevision, before.revision);
      expect(plan.affectedTrackIds, indexed.map((track) => track.id).toSet());
      expect(() => plan.roots.clear(), throwsUnsupportedError);
      expect(() => plan.tracks.clear(), throwsUnsupportedError);
      expect(() => plan.affectedTrackIds.clear(), throwsUnsupportedError);
      await expectOriginalState();
      expect(
        (await database.getLocalLibrarySnapshot()).revision,
        before.revision,
      );
      expect(await oldRoot.exists(), isTrue);
      expect(await newRoot.exists(), isTrue);
    },
  );

  test('copied old root and extra target files keep old identities without importing extras', () async {
    await File(p.join(newRoot.path, 'extra.wav')).writeAsBytes([8]);
    final result = await repository.commitLocalFolderRelocation(
      await prepare(),
    );
    expect(result.affectedTrackIds, indexed.map((track) => track.id).toSet());
    expect(result.tracks, hasLength(2));
    expect(result.tracks.every((track) => track.localIdentityPinned), isTrue);
    expect(
      result.tracks.map((track) => track.id),
      indexed.map((track) => track.id),
    );
    expect(await database.getFavoriteIds(), {indexed.first.id});
    expect((await database.getRecentHistory()).single.playCount, 1);
    expect(await oldRoot.exists(), isTrue);
    expect(await File(p.join(newRoot.path, 'extra.wav')).exists(), isTrue);
  });

  test('old root can already be absent while its entire indexed snapshot is verified', () async {
    await oldRoot.rename(p.join(fixture.path, 'retained-old'));
    final result = await repository.commitLocalFolderRelocation(
      await prepare(),
    );
    expect(result.roots, [newRoot.path]);
    expect(await database.getLastPositionMs(indexed.first.id), 23000);
  });

  test(
    'different bytes of the same size reject the whole relocation',
    () async {
      await File(p.join(newRoot.path, 'A.wav')).writeAsBytes([7, 8, 9]);
      await expectLater(
        prepare(),
        throwsA(isA<LocalFolderRelocationException>()),
      );
      await expectOriginalState();
    },
  );

  test(
    'missing target file cannot partially relocate matching songs',
    () async {
      await File(p.join(newRoot.path, '专辑', 'B.wav')).delete();
      await expectLater(
        prepare(),
        throwsA(isA<LocalFolderRelocationException>()),
      );
      await expectOriginalState();
    },
  );

  test('target content changes after preview are detected by uncached commit hashing', () async {
    final plan = await prepare();
    final file = File(p.join(newRoot.path, 'A.wav'));
    final stat = await file.stat();
    await file.writeAsBytes([7, 8, 9]);
    await file.setLastModified(stat.modified);
    await expectLater(
      repository.commitLocalFolderRelocation(plan),
      throwsA(isA<LocalFolderRelocationException>()),
    );
    await expectOriginalState();
  });

  for (final mutation in ['roots', 'scan', 'import', 'remove']) {
    test(
      'a $mutation mutation invalidates an issued preview revision',
      () async {
        final plan = await prepare();
        switch (mutation) {
          case 'roots':
            await repository.setLocalSources([
              oldRoot.path,
              p.join(fixture.path, 'another'),
            ]);
          case 'scan':
            await repository.syncLocalFolders([oldRoot.path]);
          case 'import':
            final file = await File(p.join(fixture.path, 'standalone.wav'))
                .writeAsBytes([7]);
            await repository.importLocalFiles([file.path]);
          case 'remove':
            final file = await File(p.join(fixture.path, 'standalone.wav'))
                .writeAsBytes([7]);
            final imported = await repository.importLocalFiles([file.path]);
            await repository.removeImportedLocalTracks(
              imported.tracks.map((track) => track.id),
            );
        }
        await expectLater(
          repository.commitLocalFolderRelocation(plan),
          throwsA(
            isA<LocalFolderRelocationException>().having(
              (error) => error.isStale,
              'is stale',
              isTrue,
            ),
          ),
        );
        expect(
          (await database.getTracksBySource(MusicSourceType.local))
              .where((track) => indexed.any((old) => old.id == track.id))
              .every((track) => track.filePath.startsWith(oldRoot.path)),
          isTrue,
        );
      },
    );
  }

  test('a roots mutation during commit verification is caught by the transaction CAS', () async {
    final hasher = _GateHasher();
    addTearDown(() {
      if (!hasher.release.isCompleted) hasher.release.complete();
    });
    final gated = createRepository(hasher: hasher);
    final plan = await gated.prepareLocalFolderRelocation(
      oldRoot.path,
      newRoot.path,
    );
    hasher.enabled = true;
    final committing = gated.commitLocalFolderRelocation(plan);
    final failed = expectLater(
      committing,
      throwsA(
        isA<LocalFolderRelocationException>().having(
          (error) => error.isStale,
          'is stale',
          isTrue,
        ),
      ),
    );
    await hasher.started.future;
    await database.setLocalSources([
      oldRoot.path,
      p.join(fixture.path, 'new-source'),
    ]);
    hasher.release.complete();
    await failed;
    expect(
      (await database.getLocalLibrarySnapshot()).tracks.map(
        (track) => track.filePath,
      ),
      unorderedEquals(indexed.map((track) => track.filePath)),
    );
  });

  test('cancel during verification preserves state and makes the preview single use', () async {
    var cancelled = false;
    await expectLater(
      repository.prepareLocalFolderRelocation(
        oldRoot.path,
        newRoot.path,
        isCancelled: () => cancelled,
        onProgress: (checked, _) {
          if (checked > 0) cancelled = true;
        },
      ),
      throwsA(
        isA<LocalFolderRelocationException>().having(
          (error) => error.isCancelled,
          'cancelled',
          isTrue,
        ),
      ),
    );
    await expectOriginalState();
    final plan = await prepare();
    await expectLater(
      repository.commitLocalFolderRelocation(plan, isCancelled: () => true),
      throwsA(
        isA<LocalFolderRelocationException>().having(
          (error) => error.isCancelled,
          'cancelled',
          isTrue,
        ),
      ),
    );
    await expectLater(
      repository.commitLocalFolderRelocation(plan),
      throwsA(
        isA<LocalFolderRelocationException>().having(
          (error) => error.isStale,
          'used preview',
          isTrue,
        ),
      ),
    );
    await expectOriginalState();
  });

  test(
    'a reconstructed or foreign-repository preview cannot authorize writes',
    () async {
      final plan = await prepare();
      final forged = LocalFolderRelocationPlan(
        oldRoot: plan.oldRoot,
        newRoot: plan.newRoot,
        expectedRevision: plan.expectedRevision,
        roots: plan.roots,
        tracks: plan.tracks,
        affectedTrackIds: plan.affectedTrackIds,
      );
      await expectLater(
        repository.commitLocalFolderRelocation(forged),
        throwsA(isA<LocalFolderRelocationException>()),
      );
      await expectLater(
        createRepository().commitLocalFolderRelocation(plan),
        throwsA(isA<LocalFolderRelocationException>()),
      );
      await expectOriginalState();
    },
  );

  test('concurrent commit claims only one operation for a preview', () async {
    final plan = await prepare();
    final first = repository.commitLocalFolderRelocation(plan);
    await expectLater(
      repository.commitLocalFolderRelocation(plan),
      throwsA(isA<LocalFolderRelocationException>()),
    );
    expect((await first).roots, [newRoot.path]);
  });

  test(
    'reservation failure rolls back tracks, roots and all associations',
    () async {
      final plan = await prepare();
      final before = await database.getLocalLibrarySnapshot();
      await sql.execute(
        "CREATE TRIGGER reject_reservation BEFORE INSERT ON local_identity_reservation BEGIN SELECT RAISE(ABORT, 'test reservation failure'); END",
      );
      await expectLater(
        repository.commitLocalFolderRelocation(plan),
        throwsA(isA<DatabaseException>()),
      );
      await expectOriginalState();
      final after = await database.getLocalLibrarySnapshot();
      expect(after.revision, before.revision);
      expect(after.reservedIdentityIds, before.reservedIdentityIds);
    },
  );

  test(
    'an already indexed target identity is never merged by matching content',
    () async {
      final imported = await repository.importLocalFiles([
        p.join(newRoot.path, 'A.wav'),
      ]);
      expect(imported.tracks, hasLength(1));
      await expectLater(
        prepare(),
        throwsA(isA<LocalFolderRelocationException>()),
      );
      expect((await database.getLocalLibrarySnapshot()).roots, [oldRoot.path]);
      expect(await database.getFavoriteIds(), {indexed.first.id});
    },
  );

  test(
    'nested roots, managed offline overlap and SAF locations are rejected',
    () async {
      for (final target in [
        oldRoot.path,
        p.join(oldRoot.path, 'child'),
        fixture.path,
        'content://provider/tree/music',
      ]) {
        await expectLater(
          repository.prepareLocalFolderRelocation(oldRoot.path, target),
          throwsA(isA<LocalFolderRelocationException>()),
        );
      }
      final excluded = createRepository(exclusions: () => [newRoot.path]);
      await expectLater(
        excluded.prepareLocalFolderRelocation(oldRoot.path, newRoot.path),
        throwsA(isA<LocalFolderRelocationException>()),
      );
      await expectOriginalState();
    },
  );

  test('other roots cannot overlap the original or destination', () async {
    await repository.setLocalSources([
      oldRoot.path,
      p.join(newRoot.path, '专辑'),
    ]);
    await expectLater(
      prepare(),
      throwsA(isA<LocalFolderRelocationException>()),
    );
  });

  test('target symlink escape rejects the complete preview', () async {
    final outside = await File(p.join(fixture.path, 'outside.wav'))
        .writeAsBytes([8]);
    final link = Link(p.join(newRoot.path, 'escape.wav'));
    try {
      await link.create(outside.path);
    } on FileSystemException {
      markTestSkipped('This Windows host does not grant file symlink creation');
      return;
    }
    await expectLater(
      prepare(),
      throwsA(isA<LocalFolderRelocationException>()),
    );
    await expectOriginalState();
  });

  test(
    'target read failures expose a safe message and preserve all old rows',
    () async {
      final denied = createRepository(hasher: const _DeniedHasher());
      await expectLater(
        denied.prepareLocalFolderRelocation(oldRoot.path, newRoot.path),
        throwsA(
          isA<LocalFolderRelocationException>().having(
            (error) => error.message,
            'safe message',
            isNot(contains(fixture.path)),
          ),
        ),
      );
      await expectOriginalState();
    },
  );

  test('reservations survive removal and prevent old paths claiming moved identities', () async {
    final oldId = indexed
        .firstWhere((track) => p.basename(track.filePath) == 'A.wav')
        .id;
    await repository.commitLocalFolderRelocation(await prepare());
    await repository.syncLocalFolders([]);
    expect(
      (await database.getLocalLibrarySnapshot()).reservedIdentityIds,
      contains(oldId),
    );
    expect(await database.getTracksBySource(MusicSourceType.local), isEmpty);
    final imported = (await repository.importLocalFiles([
      p.join(oldRoot.path, 'A.wav'),
    ])).tracks.single;
    expect(imported.id, startsWith('local:uid:'));
    expect(imported.id, isNot(oldId));
    expect(imported.localIdentityPinned, isTrue);
    expect(
      (await repository.importLocalFiles([imported.filePath])).tracks.single.id,
      imported.id,
    );
    expect(
      (await database.getTrackById(imported.id))?.filePath,
      imported.filePath,
    );
  });

  test(
    'consecutive relocations retain pinned IDs through full scans and imports',
    () async {
      await repository.commitLocalFolderRelocation(await prepare());
      final third = Directory(p.join(fixture.path, 'third'));
      await newRoot.rename(third.path);
      final secondPlan = await repository.prepareLocalFolderRelocation(
        newRoot.path,
        third.path,
      );
      await repository.commitLocalFolderRelocation(secondPlan);
      final rescanned = await repository.syncLocalFolders([third.path]);
      expect(
        rescanned.map((track) => track.id),
        unorderedEquals(indexed.map((track) => track.id)),
      );
      final imported = await repository.importLocalFiles([
        p.join(third.path, 'A.wav'),
      ]);
      expect(
        indexed.map((track) => track.id),
        contains(imported.tracks.single.id),
      );
      expect(await database.getFavoriteIds(), {indexed.first.id});
    },
  );

  test(
    'source initialization treats even an empty database list as authoritative',
    () async {
      await repository.setLocalSources([]);
      expect(await repository.initializeLocalSources([oldRoot.path]), isEmpty);
      expect((await database.getLocalLibrarySnapshot()).roots, isEmpty);
    },
  );
}

final class _GateHasher extends LocalContentHasher {
  var enabled = false;
  final started = Completer<void>();
  final release = Completer<void>();

  @override
  Future<String> hashFile(File file, {void Function()? checkCancelled}) async {
    if (enabled && !started.isCompleted) {
      started.complete();
      await release.future;
    }
    return super.hashFile(file, checkCancelled: checkCancelled);
  }
}

final class _DeniedHasher extends LocalContentHasher {
  const _DeniedHasher();

  @override
  Future<String> hashFile(File file, {void Function()? checkCancelled}) =>
      Future.error(FileSystemException('permission denied', file.path));
}
