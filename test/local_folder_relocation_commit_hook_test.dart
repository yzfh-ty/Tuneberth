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
  late TuneberthLibraryRepository repository;
  late _ObservedHasher hasher;
  late List<String> exclusions;
  late MusicTrack indexed;

  Future<LocalFolderRelocationPlan> prepare() =>
      repository.prepareLocalFolderRelocation(oldRoot.path, newRoot.path);

  LocalFolderRelocationResult callbackResult(LocalFolderRelocationPlan plan) =>
      LocalFolderRelocationResult(
        roots: plan.roots,
        tracks: plan.tracks,
        affectedTrackIds: plan.affectedTrackIds,
      );

  Future<void> expectOriginalTracks() async {
    final tracks = await database.getTracksBySource(MusicSourceType.local);
    expect(tracks, hasLength(1));
    expect(tracks.single.id, indexed.id);
    expect(tracks.single.filePath, indexed.filePath);
  }

  Future<void> expectCommitted(int previousRevision) async {
    final state = await database.getLocalLibrarySnapshot();
    expect(state.revision, previousRevision + 1);
    expect(state.roots, [newRoot.path]);
    expect(state.tracks.single.id, indexed.id);
    expect(state.tracks.single.filePath, p.join(newRoot.path, 'song.wav'));
    expect(state.tracks.single.localIdentityPinned, isTrue);
  }

  Future<bool> createDirectoryLink(String alias, String target) async {
    try {
      await Link(alias).create(target);
      return true;
    } on FileSystemException {
      markTestSkipped('This host does not grant directory symlink creation');
      return false;
    }
  }

  setUp(() async {
    final temp = await Directory.systemTemp.createTemp(
      'tuneberth-relocation-hook-',
    );
    fixture = Directory(await temp.resolveSymbolicLinks());
    oldRoot = await Directory(p.join(fixture.path, 'old')).create();
    newRoot = await Directory(p.join(fixture.path, 'new')).create();
    final source = await File(p.join(oldRoot.path, 'song.wav'))
        .writeAsBytes([1, 2, 3]);
    await source.copy(p.join(newRoot.path, 'song.wav'));
    final databasePath = p.join(fixture.path, 'library.db');
    database = await MusicDatabase.open(customPath: databasePath);
    sql = await databaseFactoryFfi.openDatabase(
      databasePath,
      options: OpenDatabaseOptions(singleInstance: false),
    );
    client = Open115Client();
    auth = AuthSession(tokenStore: InMemoryTokenStore(), client: client);
    hasher = _ObservedHasher();
    exclusions = [];
    repository = TuneberthLibraryRepository(
      database: database,
      cloudGateway: Open115Gateway(authSession: auth, client: client),
      localScanner: LocalLibraryScanner(
        metadataReader: LocalMetadataReader(),
        contentHasher: hasher,
        excludedDirectories: () => exclusions,
      ),
    );
    await repository.initializeLocalSources([oldRoot.path]);
    indexed = (await repository.syncLocalFolders([oldRoot.path])).single;
  });

  tearDown(() async {
    auth.dispose();
    client.dispose();
    await sql.close();
    await database.close();
    await fixture.delete(recursive: true);
  });

  test('full content hashing finishes before the commit hook enters', () async {
    final plan = await prepare();
    final started = Completer<void>();
    final release = Completer<void>();
    final events = <String>[];
    var hookEntered = false;
    addTearDown(() {
      if (!release.isCompleted) release.complete();
    });
    hasher.beforeHash = (_) async {
      events.add('hash start');
      started.complete();
      await release.future;
    };
    hasher.afterHash = (_) => events.add('hash end');
    final committing = repository.commitLocalFolderRelocation(
      plan,
      runWithCommit: (write) async {
        hookEntered = true;
        events.add('hook enter');
        final result = await write();
        events.add('hook exit');
        return result;
      },
    );
    await started.future;
    expect(hookEntered, isFalse);
    await expectOriginalTracks();
    release.complete();
    await committing;
    expect(events, ['hash start', 'hash end', 'hook enter', 'hook exit']);
    await expectCommitted(plan.expectedRevision);
  });

  test(
    'revision changes during hashing reject before entering the hook',
    () async {
      final plan = await prepare();
      var hookEntered = false;
      final changedRoots = [oldRoot.path, p.join(fixture.path, 'other')];
      hasher.beforeHash = (_) => database.setLocalSources(changedRoots);
      await expectLater(
        repository.commitLocalFolderRelocation(
          plan,
          runWithCommit: (write) async {
            hookEntered = true;
            return write();
          },
        ),
        throwsA(
          isA<LocalFolderRelocationException>().having(
            (error) => error.isStale,
            'stale revision',
            isTrue,
          ),
        ),
      );
      expect(hookEntered, isFalse);
      expect((await database.getLocalLibrarySnapshot()).roots, changedRoots);
      await expectOriginalTracks();
    },
  );

  test(
    'an exclusion changed during hashing is rechecked before writing',
    () async {
      final plan = await prepare();
      hasher.beforeHash = (_) async => exclusions = [newRoot.path];
      await expectLater(
        repository.commitLocalFolderRelocation(
          plan,
          runWithCommit: (write) => write(),
        ),
        throwsA(isA<LocalFolderRelocationException>()),
      );
      final state = await database.getLocalLibrarySnapshot();
      expect(state.roots, [oldRoot.path]);
      expect(state.revision, plan.expectedRevision);
      await expectOriginalTracks();
    },
  );

  for (final overlap in ['same', 'parent', 'child']) {
    test(
      'a $overlap managed-directory overlap introduced by the hook rejects',
      () async {
        final plan = await prepare();
        await expectLater(
          repository.commitLocalFolderRelocation(
            plan,
            runWithCommit: (write) async {
              exclusions = [
                switch (overlap) {
                  'same' => newRoot.path,
                  'parent' => fixture.path,
                  _ => p.join(newRoot.path, 'managed-downloads'),
                },
              ];
              return write();
            },
          ),
          throwsA(isA<LocalFolderRelocationException>()),
        );
        final state = await database.getLocalLibrarySnapshot();
        expect(state.roots, [oldRoot.path]);
        expect(state.revision, plan.expectedRevision);
        await expectOriginalTracks();
      },
    );
  }

  test(
    'a file changed by the hook is rejected without a second hash',
    () async {
      final plan = await prepare();
      var hashes = 0;
      hasher.afterHash = (_) => hashes++;
      await expectLater(
        repository.commitLocalFolderRelocation(
          plan,
          runWithCommit: (write) async {
            await File(p.join(newRoot.path, 'song.wav')).writeAsBytes([9, 8]);
            return write();
          },
        ),
        throwsA(isA<LocalFolderRelocationException>()),
      );
      expect(hashes, 1);
      expect((await database.getLocalLibrarySnapshot()).roots, [oldRoot.path]);
      await expectOriginalTracks();
    },
  );

  test(
    'the hook can accept only one write and the revision advances once',
    () async {
      final plan = await prepare();
      final result = await repository.commitLocalFolderRelocation(
        plan,
        runWithCommit: (write) async {
          final first = write();
          await expectLater(
            write(),
            throwsA(
              isA<LocalFolderRelocationException>().having(
                (error) => error.isStale,
                'one use write',
                isTrue,
              ),
            ),
          );
          return first;
        },
      );
      expect(result.roots, [newRoot.path]);
      await expectCommitted(plan.expectedRevision);
    },
  );

  test(
    'a hook returning without submitting cannot authorize a late write',
    () async {
      final plan = await prepare();
      late Future<LocalFolderRelocationResult> Function() lateWrite;
      await expectLater(
        repository.commitLocalFolderRelocation(
          plan,
          runWithCommit: (write) async {
            lateWrite = write;
            return callbackResult(plan);
          },
        ),
        throwsA(isA<LocalFolderRelocationException>()),
      );
      await expectLater(
        lateWrite(),
        throwsA(isA<LocalFolderRelocationException>()),
      );
      final state = await database.getLocalLibrarySnapshot();
      expect(state.roots, [oldRoot.path]);
      expect(state.revision, plan.expectedRevision);
      await expectOriginalTracks();
    },
  );

  test('a completed hook cannot use its write closure again later', () async {
    final plan = await prepare();
    late Future<LocalFolderRelocationResult> Function() lateWrite;
    await repository.commitLocalFolderRelocation(
      plan,
      runWithCommit: (write) async {
        lateWrite = write;
        return write();
      },
    );
    await expectLater(
      lateWrite(),
      throwsA(isA<LocalFolderRelocationException>()),
    );
    await expectCommitted(plan.expectedRevision);
  });

  test(
    'a callback failure before submitting preserves the original error',
    () async {
      final plan = await prepare();
      final failure = StateError('hook failed before write');
      await expectLater(
        repository.commitLocalFolderRelocation(
          plan,
          runWithCommit: (_) async => throw failure,
        ),
        throwsA(same(failure)),
      );
      final state = await database.getLocalLibrarySnapshot();
      expect(state.roots, [oldRoot.path]);
      expect(state.revision, plan.expectedRevision);
      await expectOriginalTracks();
    },
  );

  test(
    'a callback failure after a committed write returns the durable result',
    () async {
      final plan = await prepare();
      final result = await repository.commitLocalFolderRelocation(
        plan,
        runWithCommit: (write) async {
          await write();
          throw StateError('hook failed after write');
        },
      );
      expect(result.roots, [newRoot.path]);
      expect(result.affectedTrackIds, {indexed.id});
      await expectCommitted(plan.expectedRevision);
    },
  );

  test(
    'a callback failure cannot detach an accepted unawaited write',
    () async {
      final plan = await prepare();
      late Future<LocalFolderRelocationResult> accepted;
      final result = await repository.commitLocalFolderRelocation(
        plan,
        runWithCommit: (write) async {
          accepted = write();
          throw StateError('hook left while the write was running');
        },
      );
      expect(await accepted, same(result));
      await expectCommitted(plan.expectedRevision);
    },
  );

  for (final callbackThrows in [false, true]) {
    test(
      'the database failure wins when a hook ${callbackThrows ? 'rethrows another error' : 'returns a fabricated result'}',
      () async {
        final plan = await prepare();
        await sql.execute(
          'CREATE TRIGGER reject_relocation BEFORE UPDATE ON local_library_state '
          "BEGIN SELECT RAISE(ABORT, 'test write failure'); END",
        );
        await expectLater(
          repository.commitLocalFolderRelocation(
            plan,
            runWithCommit: (write) async {
              try {
                await write();
              } on DatabaseException {
                if (callbackThrows) throw StateError('replacement hook error');
              }
              return callbackResult(plan);
            },
          ),
          throwsA(isA<DatabaseException>()),
        );
        final state = await database.getLocalLibrarySnapshot();
        expect(state.roots, [oldRoot.path]);
        expect(state.revision, plan.expectedRevision);
        await expectOriginalTracks();
      },
    );
  }

  test('retargeting another source alias in the hook is rejected', () async {
    final unrelated = await Directory(p.join(fixture.path, 'unrelated'))
        .create();
    final alias = p.join(fixture.path, 'other-source');
    if (!await createDirectoryLink(alias, unrelated.path)) return;
    await repository.setLocalSources([oldRoot.path, alias]);
    final plan = await prepare();
    await expectLater(
      repository.commitLocalFolderRelocation(
        plan,
        runWithCommit: (write) async {
          await Link(alias).delete();
          await Link(alias).create(newRoot.path);
          return write();
        },
      ),
      throwsA(isA<LocalFolderRelocationException>()),
    );
    final state = await database.getLocalLibrarySnapshot();
    expect(state.roots, [oldRoot.path, alias]);
    expect(state.revision, plan.expectedRevision);
    await expectOriginalTracks();
  });

  test(
    'replacing the target root with an alias in the hook is rejected',
    () async {
      final probe = p.join(fixture.path, 'link-probe');
      if (!await createDirectoryLink(probe, oldRoot.path)) return;
      await Link(probe).delete();
      final plan = await prepare();
      await expectLater(
        repository.commitLocalFolderRelocation(
          plan,
          runWithCommit: (write) async {
            final retained = await newRoot.rename(
              p.join(fixture.path, 'retained-target'),
            );
            await Link(newRoot.path).create(retained.path);
            return write();
          },
        ),
        throwsA(isA<LocalFolderRelocationException>()),
      );
      final state = await database.getLocalLibrarySnapshot();
      expect(state.roots, [oldRoot.path]);
      expect(state.revision, plan.expectedRevision);
      await expectOriginalTracks();
    },
  );
}

final class _ObservedHasher extends LocalContentHasher {
  Future<void> Function(File)? beforeHash;
  void Function(File)? afterHash;

  @override
  Future<String> hashFile(File file, {void Function()? checkCancelled}) async {
    await beforeHash?.call(file);
    final digest = await super.hashFile(file, checkCancelled: checkCancelled);
    afterHash?.call(file);
    return digest;
  }
}
