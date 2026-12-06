import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
// Inject rejected platform acknowledgements into the existing preference API.
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:tuneberth/core/auth/auth_session.dart';
import 'package:tuneberth/core/auth/token_store.dart';
import 'package:tuneberth/core/lifecycle/runtime_graph_lifecycle.dart';
import 'package:tuneberth/core/network/open115_client.dart';
import 'package:tuneberth/core/network/open115_gateway.dart';
import 'package:tuneberth/core/storage/app_preferences.dart';
import 'package:tuneberth/core/storage/music_database.dart';
import 'package:tuneberth/features/library/data/local_library_scanner.dart';
import 'package:tuneberth/features/library/data/local_metadata_reader.dart';
import 'package:tuneberth/features/library/data/tuneberth_library_repository.dart';
import 'package:tuneberth/features/library/domain/local_folder_relocation.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/library/presentation/library_controller.dart';

class _FolderStore extends InMemorySharedPreferencesStore {
  _FolderStore() : super.empty();

  bool rejectFolderWrites = false;
  int rejected = 0;

  @override
  Future<bool> setValue(String valueType, String key, Object value) {
    if (rejectFolderWrites && key.endsWith('tuneberth.local.folders')) {
      rejected++;
      return Future.value(false);
    }
    return super.setValue(valueType, key, value);
  }
}

Future<void> _withoutPlayback(
  Set<String> _,
  Future<List<MusicTrack>> Function() commit,
) async {
  await commit();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory directory;
  late Directory oldRoot;
  late Directory newRoot;
  late MusicDatabase database;
  late Open115Client client;
  late AuthSession auth;
  late Open115Gateway gateway;
  late TuneberthLibraryRepository repository;
  late LibraryController library;
  late RuntimeGraphLifecycle lifecycle;
  late AppPreferences preferences;
  late _FolderStore store;
  late List<MusicTrack> originalTracks;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    store = _FolderStore();
    SharedPreferencesStorePlatform.instance = store;
    preferences = await AppPreferences.load();
    final temporary = await Directory.systemTemp.createTemp(
      'tuneberth-relocation-controller-',
    );
    directory = Directory(await temporary.resolveSymbolicLinks());
    oldRoot = await Directory(p.join(directory.path, '原音乐目录')).create();
    newRoot = await Directory(p.join(directory.path, '新音乐目录')).create();
    for (var i = 0; i < 2; i++) {
      final file = await File(p.join(oldRoot.path, '夜航$i.wav'))
          .writeAsBytes(List<int>.generate(128, (index) => (index + i) % 251));
      await file.copy(p.join(newRoot.path, p.basename(file.path)));
    }
    await preferences.setLocalFolders([oldRoot.path]);
    database = await MusicDatabase.openInMemory();
    client = Open115Client(
      httpClient: MockClient((_) async {
        throw StateError('Unexpected network');
      }),
    );
    auth = AuthSession(tokenStore: InMemoryTokenStore(), client: client);
    gateway = Open115Gateway(authSession: auth, client: client);
    repository = TuneberthLibraryRepository(
      database: database,
      cloudGateway: gateway,
      localScanner: LocalLibraryScanner(metadataReader: LocalMetadataReader()),
    );
    lifecycle = RuntimeGraphLifecycle.active();
    library = LibraryController(
      authSession: auth,
      repository: repository,
      preferences: preferences,
      lifecycle: lifecycle,
    );
    await library.initialize();
    await library.syncLocal();
    originalTracks = await database.getTracksBySource(MusicSourceType.local);
    expect(originalTracks, hasLength(2));
    await library.setFavorites([originalTracks.first.id], true);
    final playlist = await library.createPlaylist('保留顺序');
    await library.addTracksToPlaylist(
      playlist!,
      originalTracks.map((track) => track.id),
    );
    await database.recordPlayback(
      originalTracks.first.id,
      positionMs: 42000,
      incrementPlayCount: true,
    );
  });

  tearDown(() async {
    await library.close();
    gateway.dispose();
    auth.dispose();
    client.dispose();
    await database.close();
    await directory.delete(recursive: true);
  });

  Future<void> preservedAssociations() async {
    expect(await database.getFavoriteIds(), {originalTracks.first.id});
    expect(
      (await database.getPlaylists()).single.trackIds,
      originalTracks.map((track) => track.id).toList(),
    );
    final history = (await database.getRecentHistory()).single;
    expect(history.trackId, originalTracks.first.id);
    expect(history.playCount, 1);
    expect(history.lastPositionMs, 42000);
  }

  test(
    'admitted relocation retains its private transaction after retirement',
    () async {
      final picker = Completer<void>();
      addTearDown(() {
        if (!picker.isCompleted) picker.complete();
      });
      final reached = Completer<void>();
      late LibraryContinuation saved;
      final relocating = library.withAcceptedContinuation((continuation) async {
        saved = continuation;
        reached.complete();
        await picker.future;
        return continuation.relocateLocalFolder(
          oldRoot.path,
          newRoot.path,
          runWithPlayback: _withoutPlayback,
        );
      });
      await reached.future;
      lifecycle.retire();
      library.beginRetirement();
      var drained = false;
      final drain = library.drainForRetirement().then((_) => drained = true);
      await Future<void>.delayed(Duration.zero);
      expect(drained, isFalse);
      picker.complete();
      final outcome = await relocating;
      await drain;
      expect(outcome, isNotNull);
      expect(outcome!.warning, isNull);
      expect((await database.getLocalLibrarySnapshot()).roots, [newRoot.path]);
      expect(preferences.localFolders, [newRoot.path]);
      expect(library.localFolders, [newRoot.path]);
      await preservedAssociations();
      expect(
        () => saved.relocateLocalFolder(
          newRoot.path,
          oldRoot.path,
          runWithPlayback: _withoutPlayback,
        ),
        throwsStateError,
      );
      expect((await database.getLocalLibrarySnapshot()).roots, [newRoot.path]);
    },
  );

  test('successful relocation publishes committed roots and preserves associations', () async {
    final outcome = await library.relocateLocalFolder(
      oldRoot.path,
      newRoot.path,
      runWithPlayback: _withoutPlayback,
    );
    expect(outcome, isNotNull);
    expect(outcome!.warning, isNull);
    expect(
      outcome.result.affectedTrackIds,
      originalTracks.map((track) => track.id).toSet(),
    );
    expect(library.localFolders, [newRoot.path]);
    expect(preferences.localFolders, [newRoot.path]);
    expect(
      library.rawTracks.every(
        (track) => p.isWithin(newRoot.path, track.filePath),
      ),
      isTrue,
    );
    expect(library.isRelocatingLocalFolder, isFalse);
    for (final track in originalTracks) {
      expect(await File(track.filePath).exists(), isTrue);
    }
    await preservedAssociations();
  });

  test('rejected mirror write reports durable success and restart repairs the mirror', () async {
    store.rejectFolderWrites = true;
    final outcome = await library.relocateLocalFolder(
      oldRoot.path,
      newRoot.path,
      runWithPlayback: _withoutPlayback,
    );
    expect(outcome, isNotNull);
    expect(outcome!.warning, contains('设置镜像未能保存'));
    expect(store.rejected, 1);
    expect(library.localFolders, [newRoot.path]);
    expect(preferences.localFolders, [oldRoot.path]);
    await preservedAssociations();

    await library.close();
    store.rejectFolderWrites = false;
    library = LibraryController(
      authSession: auth,
      repository: repository,
      preferences: preferences,
    );
    await library.initialize();
    expect(library.localFolders, [newRoot.path]);
    expect(preferences.localFolders, [newRoot.path]);
    expect(
      library.rawTracks.map((track) => track.id).toSet(),
      originalTracks.map((track) => track.id).toSet(),
    );
  });

  test(
    'authoritative roots remain usable when startup mirror repair is rejected',
    () async {
      await repository.setLocalSources([newRoot.path]);
      await library.close();
      store.rejectFolderWrites = true;
      library = LibraryController(
        authSession: auth,
        repository: repository,
        preferences: preferences,
      );
      await library.initialize();
      expect(library.localFolders, [newRoot.path]);
      expect(preferences.localFolders, [oldRoot.path]);
      expect(library.errorMessage, contains('数据库中的音乐来源'));
      expect(library.rawTracks, hasLength(2));
      expect(store.rejected, 1);
    },
  );

  test(
    'post-commit playback failure never claims rollback or restores old roots',
    () async {
      final outcome = await library.relocateLocalFolder(
        oldRoot.path,
        newRoot.path,
        runWithPlayback: (_, commit) async {
          await commit();
          throw StateError('private native detail');
        },
      );
      expect(outcome, isNotNull);
      expect(outcome!.warning, contains('当前播放恢复未完成'));
      expect(outcome.message, isNot(contains('private')));
      expect(library.localFolders, [newRoot.path]);
      expect(preferences.localFolders, [newRoot.path]);
      await preservedAssociations();
    },
  );

  test(
    'missing target files fail before the playback barrier and keep old roots',
    () async {
      await File(p.join(newRoot.path, '夜航1.wav')).delete();
      var playbackEntered = false;
      await expectLater(
        library.relocateLocalFolder(
          oldRoot.path,
          newRoot.path,
          runWithPlayback: (_, commit) async {
            playbackEntered = true;
            await commit();
          },
        ),
        throwsA(isA<LocalFolderRelocationException>()),
      );
      expect(playbackEntered, isFalse);
      expect(library.localFolders, [oldRoot.path]);
      expect(preferences.localFolders, [oldRoot.path]);
      expect((await database.getLocalLibrarySnapshot()).roots, [oldRoot.path]);
      await preservedAssociations();
    },
  );

  test('immediate cancellation revokes preparation before the first task microtask', () async {
    final task = library.relocateLocalFolder(
      oldRoot.path,
      newRoot.path,
      runWithPlayback: _withoutPlayback,
    );
    expect(library.isRelocatingLocalFolder, isTrue);
    library.cancelScan();
    expect(await task, isNull);
    expect(library.localFolders, [oldRoot.path]);
    expect((await database.getLocalLibrarySnapshot()).roots, [oldRoot.path]);
    await preservedAssociations();
  });

  test(
    'cancellation from a verification progress listener leaves original state',
    () async {
      var cancelled = false;
      void listener() {
        if (!cancelled && (library.scanStatus?.contains('1 /') ?? false)) {
          cancelled = true;
          library.cancelScan();
        }
      }

      library.addListener(listener);
      final result = await library.relocateLocalFolder(
        oldRoot.path,
        newRoot.path,
        runWithPlayback: _withoutPlayback,
      );
      library.removeListener(listener);
      expect(cancelled, isTrue);
      expect(result, isNull);
      expect(library.localFolders, [oldRoot.path]);
      await preservedAssociations();
    },
  );

  test('close waits an accepted relocation and cancellation before commit remains truthful', () async {
    final entered = Completer<void>();
    final release = Completer<void>();
    final task = library.relocateLocalFolder(
      oldRoot.path,
      newRoot.path,
      runWithPlayback: (_, commit) async {
        entered.complete();
        await release.future;
        await commit();
      },
    );
    await entered.future;
    var closed = false;
    final closing = library.close().then((_) => closed = true);
    await Future<void>.delayed(Duration.zero);
    expect(closed, isFalse);
    release.complete();
    expect(await task, isNull);
    await closing;
    expect((await database.getLocalLibrarySnapshot()).roots, [oldRoot.path]);
    await preservedAssociations();
  });

  test('competing source mutations are refused while relocation owns the source snapshot', () async {
    final entered = Completer<void>();
    final release = Completer<void>();
    final task = library.relocateLocalFolder(
      oldRoot.path,
      newRoot.path,
      runWithPlayback: (_, commit) async {
        entered.complete();
        await release.future;
        await commit();
      },
    );
    await entered.future;
    await expectLater(
      library.addLocalFolder(p.join(directory.path, 'other')),
      throwsStateError,
    );
    await expectLater(
      library.removeLocalFolder(oldRoot.path),
      throwsStateError,
    );
    await library.syncLocal();
    library.cancelScan();
    release.complete();
    expect(await task, isNull);
    expect(library.localFolders, [oldRoot.path]);
    await preservedAssociations();
  });
}
