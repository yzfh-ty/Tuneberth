import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
// Controlled acknowledgements for the app's existing preferences dependency.
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:tuneberth/core/auth/auth_session.dart';
import 'package:tuneberth/core/auth/token_store.dart';
import 'package:tuneberth/core/network/open115_client.dart';
import 'package:tuneberth/core/network/open115_gateway.dart';
import 'package:tuneberth/core/storage/app_preferences.dart';
import 'package:tuneberth/core/storage/music_database.dart';
import 'package:tuneberth/features/library/data/local_library_scanner.dart';
import 'package:tuneberth/features/library/data/local_metadata_reader.dart';
import 'package:tuneberth/features/library/data/tuneberth_library_repository.dart';
import 'package:tuneberth/features/library/domain/library_catalog_snapshot.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/library/presentation/library_controller.dart';

const _foldersKey = 'tuneberth.local.folders';
const _standalone = MusicTrack(
  id: 'local:saf:standalone',
  sourceId: 'standalone:local:saf:standalone',
  sourceType: MusicSourceType.local,
  title: 'Independent import',
  fileName: 'Independent.flac',
  extension: 'flac',
  filePath: 'content://fixture/document/standalone',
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

class _FolderStore extends InMemorySharedPreferencesStore {
  _FolderStore() : super.empty();

  final writes = <List<String>>[];
  _Gate? nextWrite;
  bool failNextWrite = false;
  bool rejectNextWrite = false;
  int active = 0;
  int maximumActive = 0;

  @override
  Future<bool> setValue(String valueType, String key, Object value) async {
    if (!key.endsWith(_foldersKey)) {
      return super.setValue(valueType, key, value);
    }
    final snapshot = (value as List).cast<String>().toList();
    writes.add(snapshot);
    active++;
    if (active > maximumActive) maximumActive = active;
    try {
      final gate = nextWrite;
      nextWrite = null;
      await gate?.hold();
      if (failNextWrite) {
        failNextWrite = false;
        throw StateError('private preference fixture path');
      }
      if (rejectNextWrite) {
        rejectNextWrite = false;
        return false;
      }
      return await super.setValue(valueType, key, snapshot);
    } finally {
      active--;
    }
  }

  Future<List<String>> committedFolders() async {
    final values = await getAll();
    final saved = values.entries.where(
      (entry) => entry.key.endsWith(_foldersKey),
    );
    return saved.isEmpty
        ? []
        : (saved.single.value as List).cast<String>().toList();
  }
}

MusicTrack _folderTrack(String folder) {
  final file = p.join(folder, 'Song.flac');
  return MusicTrack(
    id: LocalLibraryScanner.stableIdForPath(file),
    sourceId: folder,
    sourceType: MusicSourceType.local,
    title: p.basename(folder),
    fileName: 'Song.flac',
    extension: 'flac',
    filePath: file,
    metadataLoaded: true,
  );
}

class _ScanCall {
  _ScanCall(this.folders, this.cancelled, this.progress);

  final List<String> folders;
  final bool Function() cancelled;
  final void Function(int, int)? progress;
}

class _Scanner extends LocalLibraryScanner {
  _Scanner() : super(metadataReader: LocalMetadataReader());

  final calls = <_ScanCall>[];
  final gates = <int, _Gate>{};
  bool failFirst = false;
  int active = 0;
  int maximumActive = 0;

  @override
  Future<List<MusicTrack>> scanFolders(
    List<String> folders, {
    Map<String, MusicTrack> existingById = const {},
    void Function(int scannedFiles, int totalFound)? onProgress,
    bool Function()? isCancelled,
  }) async {
    final call = _ScanCall(
      List.of(folders),
      isCancelled ?? () => false,
      onProgress,
    );
    calls.add(call);
    final number = calls.length;
    active++;
    if (active > maximumActive) maximumActive = active;
    try {
      onProgress?.call(0, 0);
      await gates[number]?.hold();
      if (failFirst && number == 1) {
        throw const FileSystemException('private obsolete scan path');
      }
      // Deliberately return stale rows even after cancellation. The real
      // repository must reject their commit using the controller's guard.
      return [for (final folder in folders) _folderTrack(folder)];
    } finally {
      active--;
    }
  }
}

class _Repository extends TuneberthLibraryRepository {
  _Repository({
    required super.database,
    required Open115Gateway gateway,
    required _Scanner scanner,
  }) : super(cloudGateway: gateway, localScanner: scanner);

  final scans = <List<String>>[];
  final commits = <Set<String>>[];
  _Gate? nextRead;

  @override
  Future<List<MusicTrack>> syncLocalFolders(
    List<String> folders, {
    void Function(int scannedFiles, int foundTracks)? onProgress,
    bool Function()? isCancelled,
  }) async {
    scans.add(List.of(folders));
    final result = await super.syncLocalFolders(
      folders,
      onProgress: onProgress,
      isCancelled: isCancelled,
    );
    commits.add(result.map((track) => track.id).toSet());
    return result;
  }

  @override
  Future<LibraryCatalogSnapshot> loadCatalogSnapshot() async {
    final snapshot = await super.loadCatalogSnapshot();
    final gate = nextRead;
    nextRead = null;
    await gate?.hold();
    return snapshot;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late MusicDatabase database;
  late Open115Client client;
  late AuthSession auth;
  late Open115Gateway gateway;
  late _FolderStore store;
  late AppPreferences preferences;
  late _Scanner scanner;
  late _Repository repository;
  late LibraryController controller;
  late String folderA;
  late String folderB;
  late String folderC;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    store = _FolderStore();
    SharedPreferencesStorePlatform.instance = store;
    preferences = await AppPreferences.load();
    folderA = p.join(Directory.systemTemp.path, 'source-race-A');
    folderB = p.join(Directory.systemTemp.path, 'source-race-B');
    folderC = p.join(Directory.systemTemp.path, 'source-race-C');
    await preferences.setLocalFolders([folderA]);
    store.writes.clear();
    database = await MusicDatabase.openInMemory();
    await database.upsertTracks([_standalone]);
    client = Open115Client(
      httpClient: MockClient((_) async {
        throw StateError('Unexpected fixture transport request');
      }),
    );
    auth = AuthSession(tokenStore: InMemoryTokenStore(), client: client);
    gateway = Open115Gateway(authSession: auth, client: client);
    scanner = _Scanner();
    repository = _Repository(
      database: database,
      gateway: gateway,
      scanner: scanner,
    );
    controller = LibraryController(
      authSession: auth,
      repository: repository,
      preferences: preferences,
    );
    await controller.initialize();
  });

  tearDown(() async {
    await controller.close();
    gateway.dispose();
    auth.dispose();
    client.dispose();
    await database.close();
  });

  test('removing a source revokes the active commit and rescans the latest empty folders', () async {
    final gate = _Gate();
    scanner.gates[1] = gate;
    final scanning = controller.syncLocal();
    await gate.entered.future;

    final removing = controller.removeLocalFolder(folderA);
    expect(controller.localFolders, isEmpty);
    expect(scanner.calls.single.cancelled(), isTrue);
    final status = controller.scanStatus;
    scanner.calls.single.progress?.call(999, 999);
    expect(controller.scanStatus, status);
    final joining = controller.syncLocal();
    expect(identical(scanning, joining), isTrue);
    gate.open();
    await Future.wait([scanning, removing, joining]);

    expect(repository.scans, [
      [folderA],
      <String>[],
    ]);
    expect(repository.commits, [
      {_standalone.id},
    ]);
    expect((await database.getAllTracks()).map((track) => track.id), [
      _standalone.id,
    ]);
    expect(controller.rawTracks.single.id, _standalone.id);
    expect(preferences.localFolders, isEmpty);
    expect(await store.committedFolders(), isEmpty);
    expect(scanner.maximumActive, 1);
    expect(controller.errorMessage, isNull);
  });

  test('adding a source during a scan replaces its authority and scans both current folders', () async {
    final gate = _Gate();
    scanner.gates[1] = gate;
    final scanning = controller.syncLocal();
    await gate.entered.future;

    final adding = controller.addLocalFolder(folderB);
    expect(scanner.calls.single.cancelled(), isTrue);
    gate.open();
    await Future.wait([scanning, adding]);

    expect(repository.scans, [
      [folderA],
      [folderA, folderB],
    ]);
    expect(repository.commits, [
      {_standalone.id, _folderTrack(folderA).id, _folderTrack(folderB).id},
    ]);
    expect(controller.localFolders, [folderA, folderB]);
    expect(await store.committedFolders(), [folderA, folderB]);
    expect(scanner.maximumActive, 1);
  });

  test('rapid add remove add keeps preference writes ordered and coalesces the final scan', () async {
    final oldScan = _Gate();
    scanner.gates[1] = oldScan;
    final scanning = controller.syncLocal();
    await oldScan.entered.future;
    final writing = _Gate();
    store.nextWrite = writing;

    final addingB = controller.addLocalFolder(folderB);
    final removingA = controller.removeLocalFolder(folderA);
    final addingC = controller.addLocalFolder(folderC);
    await writing.entered.future;
    expect(controller.localFolders, [folderB, folderC]);
    expect(store.writes, [
      [folderA, folderB],
    ]);
    oldScan.open();
    await Future<void>.delayed(Duration.zero);
    expect(repository.scans, [
      [folderA],
    ]);
    writing.open();
    await Future.wait([scanning, addingB, removingA, addingC]);

    expect(store.writes, [
      [folderA, folderB],
      [folderB],
      [folderB, folderC],
    ]);
    expect(store.maximumActive, 1);
    expect(await store.committedFolders(), [folderB, folderC]);
    expect(repository.scans, [
      [folderA],
      [folderB, folderC],
    ]);
    expect(repository.commits, [
      {_standalone.id, _folderTrack(folderB).id, _folderTrack(folderC).id},
    ]);
    expect(scanner.maximumActive, 1);
    expect(
      controller.rawTracks.map((track) => track.id).toSet(),
      repository.commits.single,
    );
  });

  test('duplicate sync callers await the same real scan instead of returning early', () async {
    final gate = _Gate();
    scanner.gates[1] = gate;
    final first = controller.syncLocal();
    await gate.entered.future;
    final second = controller.syncLocal();
    var finished = false;
    final waiting = second.then((_) => finished = true);
    await Future<void>.delayed(Duration.zero);
    expect(identical(first, second), isTrue);
    expect(finished, isFalse);
    gate.open();
    await Future.wait([first, waiting]);

    expect(repository.scans, [
      [folderA],
    ]);
    expect(finished, isTrue);
  });

  test('sync while settings are pending waits for the latest acknowledged folder snapshot', () async {
    final writing = _Gate();
    store.nextWrite = writing;
    final addingB = controller.addLocalFolder(folderB);
    await writing.entered.future;
    final addingC = controller.addLocalFolder(folderC);
    final syncing = controller.syncLocal();
    await Future<void>.delayed(Duration.zero);
    expect(store.writes, [
      [folderA, folderB],
    ]);
    expect(repository.scans, isEmpty);
    writing.open();
    await Future.wait([addingB, addingC, syncing]);

    expect(repository.scans, [
      [folderA, folderB, folderC],
    ]);
    expect(store.writes, [
      [folderA, folderB],
      [folderA, folderB, folderC],
    ]);
    expect(await store.committedFolders(), [folderA, folderB, folderC]);
    expect(store.maximumActive, 1);
  });

  test(
    'cancelScan while settings are pending prevents a delayed scan restart',
    () async {
      final writing = _Gate();
      store.nextWrite = writing;
      final adding = controller.addLocalFolder(folderB);
      await writing.entered.future;
      controller.cancelScan();
      writing.open();
      await adding;

      expect(repository.scans, isEmpty);
      expect(controller.rawTracks.single.id, _standalone.id);
      expect(controller.errorMessage, isNull);
      await controller.syncLocal();
      expect(repository.scans, [
        [folderA, folderB],
      ]);
    },
  );

  test('close waits for an outstanding preference write and starts no scan afterward', () async {
    final writing = _Gate();
    store.nextWrite = writing;
    final adding = controller.addLocalFolder(folderB);
    await writing.entered.future;
    var closed = false;
    final closing = controller.close().then((_) => closed = true);
    await Future<void>.delayed(Duration.zero);
    expect(closed, isFalse);
    writing.open();
    await Future.wait([adding, closing]);

    expect(closed, isTrue);
    expect(repository.scans, isEmpty);
    expect(await store.committedFolders(), [folderA, folderB]);
    await controller.addLocalFolder(folderC);
    await controller.removeLocalFolder(folderA);
    expect(controller.localFolders, [folderA, folderB]);
    expect(store.writes, [
      [folderA, folderB],
    ]);
  });

  test('close from a source change notification still drains its registered preference task', () async {
    final writing = _Gate();
    store.nextWrite = writing;
    Future<void>? closing;
    var closed = false;
    controller.addListener(() {
      if (controller.localFolders.contains(folderB)) {
        closing ??= controller.close().then((_) => closed = true);
      }
    });

    final adding = controller.addLocalFolder(folderB);
    await writing.entered.future;
    await Future<void>.delayed(Duration.zero);
    expect(closing, isNotNull);
    expect(closed, isFalse);
    writing.open();
    await adding;
    await closing;

    expect(closed, isTrue);
    expect(repository.scans, isEmpty);
  });

  test(
    'source changes invalidate an already-started older projection reload',
    () async {
      final read = _Gate();
      repository.nextRead = read;
      final scanning = controller.syncLocal();
      await read.entered.future;
      final afterRemoval = <Set<String>>[];
      controller.addListener(() {
        if (controller.localFolders.isEmpty) {
          afterRemoval.add(
            controller.rawTracks.map((track) => track.id).toSet(),
          );
        }
      });

      final removing = controller.removeLocalFolder(folderA);
      read.open();
      await Future.wait([scanning, removing]);

      expect(afterRemoval, isNotEmpty);
      expect(
        afterRemoval.every((ids) => !ids.contains(_folderTrack(folderA).id)),
        isTrue,
      );
      expect(controller.rawTracks.single.id, _standalone.id);
      expect((await database.getAllTracks()).single.id, _standalone.id);
    },
  );

  test('an obsolete scan failure cannot overwrite the latest successful source state', () async {
    final gate = _Gate();
    scanner.gates[1] = gate;
    scanner.failFirst = true;
    final scanning = controller.syncLocal();
    await gate.entered.future;
    final removing = controller.removeLocalFolder(folderA);
    gate.open();
    await Future.wait([scanning, removing]);

    expect(repository.scans, [
      [folderA],
      <String>[],
    ]);
    expect(controller.errorMessage, isNull);
    expect(controller.rawTracks.single.id, _standalone.id);
  });

  test('a preference failure prevents scanning and a later source edit recovers the queue', () async {
    store.failNextWrite = true;
    await expectLater(
      controller.addLocalFolder(folderB),
      throwsA(
        isA<StateError>().having(
          (error) => error.message,
          'message',
          '本地文件夹设置未能保存，请重试',
        ),
      ),
    );
    expect(repository.scans, isEmpty);
    expect(controller.errorMessage, '本地文件夹设置未能保存，请重试');
    expect(controller.errorMessage, isNot(contains('private')));
    expect(preferences.localFolders, [folderA]);

    await controller.removeLocalFolder(folderA);

    expect(repository.scans, [
      [folderB],
    ]);
    expect(await store.committedFolders(), [folderB]);
    expect(controller.errorMessage, isNull);
  });

  test('a false preference acknowledgement prevents scanning and restores the saved folders', () async {
    store.rejectNextWrite = true;

    await expectLater(
      controller.addLocalFolder(folderB),
      throwsA(
        isA<StateError>().having(
          (error) => error.message,
          'message',
          '本地文件夹设置未能保存，请重试',
        ),
      ),
    );

    expect(repository.scans, isEmpty);
    expect(scanner.calls, isEmpty);
    expect(preferences.localFolders, [folderA]);
    expect(await store.committedFolders(), [folderA]);
    expect(controller.errorMessage, '本地文件夹设置未能保存，请重试');
    expect(controller.rawTracks.single.id, _standalone.id);
  });

  test('a source edit after a false acknowledgement recovers the ordered writes and scan', () async {
    store.rejectNextWrite = true;
    await expectLater(
      controller.addLocalFolder(folderB),
      throwsA(isA<StateError>()),
    );

    await controller.removeLocalFolder(folderA);

    expect(store.writes, [
      [folderA, folderB],
      [folderB],
    ]);
    expect(store.maximumActive, 1);
    expect(repository.scans, [
      [folderB],
    ]);
    expect(preferences.localFolders, [folderB]);
    expect(await store.committedFolders(), [folderB]);
    expect(controller.errorMessage, isNull);
    expect(controller.rawTracks.map((track) => track.id).toSet(), {
      _standalone.id,
      _folderTrack(folderB).id,
    });
  });

  test('a false preference write reloads the optimistic cache before completing its error', () async {
    final gate = _Gate();
    store.nextWrite = gate;
    store.rejectNextWrite = true;
    final writing = preferences.setLocalFolders([folderA, folderB]);
    final failure = expectLater(
      writing,
      throwsA(
        isA<StateError>().having(
          (error) => error.message,
          'message',
          '本地文件夹设置未能保存，请重试',
        ),
      ),
    );
    await gate.entered.future;

    expect(preferences.localFolders, [folderA, folderB]);
    expect(await store.committedFolders(), [folderA]);
    gate.open();
    await failure;

    expect(preferences.localFolders, [folderA]);
    expect(await store.committedFolders(), [folderA]);
    expect(repository.scans, isEmpty);
  });

  for (final throwsError in [false, true]) {
    final failure = throwsError ? 'an exception' : 'a false acknowledgement';

    test('adding the same desired folder retries after $failure', () async {
      store.failNextWrite = throwsError;
      store.rejectNextWrite = !throwsError;
      await expectLater(
        controller.addLocalFolder(folderB),
        throwsA(isA<StateError>()),
      );
      expect(controller.localFolders, [folderA, folderB]);
      expect(preferences.localFolders, [folderA]);
      expect(repository.scans, isEmpty);

      await controller.addLocalFolder(' $folderB ');

      expect(store.writes, [
        [folderA, folderB],
        [folderA, folderB],
      ]);
      expect(repository.scans, [
        [folderA, folderB],
      ]);
      expect(controller.localFolders, [folderA, folderB]);
      expect(preferences.localFolders, [folderA, folderB]);
      expect(await store.committedFolders(), [folderA, folderB]);
      expect(controller.errorMessage, isNull);
      expect(store.maximumActive, 1);
    });

    test(
      'explicit sync retries after $failure and concurrent callers wait for its acknowledgement',
      () async {
        store.failNextWrite = throwsError;
        store.rejectNextWrite = !throwsError;
        await expectLater(
          controller.addLocalFolder(folderB),
          throwsA(isA<StateError>()),
        );
        final gate = _Gate();
        store.nextWrite = gate;
        var firstFinished = false;
        final retrying = controller.syncLocal().then(
          (_) => firstFinished = true,
        );
        await gate.entered.future;
        var secondFinished = false;
        final joining = controller.syncLocal().then(
          (_) => secondFinished = true,
        );
        await Future<void>.delayed(Duration.zero);

        expect(firstFinished, isFalse);
        expect(secondFinished, isFalse);
        expect(repository.scans, isEmpty);
        expect(store.writes, [
          [folderA, folderB],
          [folderA, folderB],
        ]);
        gate.open();
        await Future.wait([retrying, joining]);

        expect(repository.scans, [
          [folderA, folderB],
        ]);
        expect(await store.committedFolders(), [folderA, folderB]);
        expect(controller.errorMessage, isNull);
        expect(store.writes, hasLength(2));
        expect(store.maximumActive, 1);
        expect(scanner.maximumActive, 1);
      },
    );
  }

  test('a failed explicit sync retries only once and a later explicit sync can recover', () async {
    store.rejectNextWrite = true;
    await expectLater(
      controller.addLocalFolder(folderB),
      throwsA(isA<StateError>()),
    );
    store.rejectNextWrite = true;

    await controller.syncLocal();
    await Future<void>.delayed(Duration.zero);

    expect(store.writes, hasLength(2));
    expect(repository.scans, isEmpty);
    expect(preferences.localFolders, [folderA]);
    expect(controller.errorMessage, '本地文件夹设置未能保存，请重试');

    await controller.syncLocal();

    expect(store.writes, hasLength(3));
    expect(repository.scans, [
      [folderA, folderB],
    ]);
    expect(controller.errorMessage, isNull);
  });

  test('sync requested from the failure notification replaces the failed worker snapshot', () async {
    store.rejectNextWrite = true;
    Future<void>? retrying;
    controller.addListener(() {
      if (controller.errorMessage == '本地文件夹设置未能保存，请重试') {
        retrying ??= controller.syncLocal();
      }
    });

    await expectLater(
      controller.addLocalFolder(folderB),
      throwsA(isA<StateError>()),
    );
    expect(retrying, isNotNull);
    await retrying;

    expect(store.writes, [
      [folderA, folderB],
      [folderA, folderB],
    ]);
    expect(repository.scans, [
      [folderA, folderB],
    ]);
    expect(controller.errorMessage, isNull);
  });

  test('a newer source edit supersedes a failed explicit retry without poisoning its saved generation', () async {
    store.rejectNextWrite = true;
    await expectLater(
      controller.addLocalFolder(folderB),
      throwsA(isA<StateError>()),
    );
    final gate = _Gate();
    store.nextWrite = gate;
    store.rejectNextWrite = true;
    final retrying = controller.syncLocal();
    await gate.entered.future;
    final adding = controller.addLocalFolder(folderC);
    gate.open();
    await Future.wait([retrying, adding]);

    expect(repository.scans, [
      [folderA, folderB, folderC],
    ]);
    expect(await store.committedFolders(), [folderA, folderB, folderC]);
    expect(controller.errorMessage, isNull);
    await controller.addLocalFolder(folderC);
    expect(store.writes, hasLength(3));
    expect(store.maximumActive, 1);
  });

  test(
    'close waits for an explicit retry write and never starts its scan',
    () async {
      store.rejectNextWrite = true;
      await expectLater(
        controller.addLocalFolder(folderB),
        throwsA(isA<StateError>()),
      );
      final gate = _Gate();
      store.nextWrite = gate;
      final retrying = controller.syncLocal();
      await gate.entered.future;
      var closed = false;
      final closing = controller.close().then((_) => closed = true);
      await Future<void>.delayed(Duration.zero);
      expect(closed, isFalse);
      gate.open();
      await Future.wait([retrying, closing]);

      expect(closed, isTrue);
      expect(repository.scans, isEmpty);
      expect(await store.committedFolders(), [folderA, folderB]);
      await controller.syncLocal();
      await controller.addLocalFolder(folderB);
      expect(store.writes, hasLength(2));
    },
  );

  test(
    'cancelling while an explicit retry is saving prevents its delayed scan',
    () async {
      store.rejectNextWrite = true;
      await expectLater(
        controller.addLocalFolder(folderB),
        throwsA(isA<StateError>()),
      );
      final gate = _Gate();
      store.nextWrite = gate;
      final retrying = controller.syncLocal();
      await gate.entered.future;
      controller.cancelScan();
      gate.open();
      await retrying;

      expect(repository.scans, isEmpty);
      expect(await store.committedFolders(), [folderA, folderB]);
      await controller.syncLocal();
      expect(store.writes, hasLength(2));
      expect(repository.scans, [
        [folderA, folderB],
      ]);
    },
  );

  test('close immediately after dispatching a retry drains its write before returning', () async {
    store.rejectNextWrite = true;
    await expectLater(
      controller.addLocalFolder(folderB),
      throwsA(isA<StateError>()),
    );
    final gate = _Gate();
    store.nextWrite = gate;
    final retrying = controller.syncLocal();
    var closed = false;
    final closing = controller.close().then((_) => closed = true);
    await gate.entered.future;
    await Future<void>.delayed(Duration.zero);

    expect(closed, isFalse);
    expect(repository.scans, isEmpty);
    gate.open();
    await Future.wait([retrying, closing]);

    expect(closed, isTrue);
    expect(await store.committedFolders(), [folderA, folderB]);
    expect(repository.scans, isEmpty);
  });

  test('cancel immediately after dispatching a retry revokes the not-yet-started scan', () async {
    store.rejectNextWrite = true;
    await expectLater(
      controller.addLocalFolder(folderB),
      throwsA(isA<StateError>()),
    );
    final gate = _Gate();
    store.nextWrite = gate;
    final retrying = controller.syncLocal();
    controller.cancelScan();
    await gate.entered.future;
    gate.open();
    await retrying;

    expect(repository.scans, isEmpty);
    expect(await store.committedFolders(), [folderA, folderB]);
    await controller.syncLocal();
    expect(store.writes, hasLength(2));
    expect(repository.scans, [
      [folderA, folderB],
    ]);
  });

  test('a source change after an immediate cancel explicitly authorizes the latest folders', () async {
    store.rejectNextWrite = true;
    await expectLater(
      controller.addLocalFolder(folderB),
      throwsA(isA<StateError>()),
    );
    final gate = _Gate();
    store.nextWrite = gate;
    final retrying = controller.syncLocal();
    controller.cancelScan();
    final adding = controller.addLocalFolder(folderC);
    await gate.entered.future;
    expect(repository.scans, isEmpty);
    gate.open();
    await Future.wait([retrying, adding]);

    expect(repository.scans, [
      [folderA, folderB, folderC],
    ]);
    expect(await store.committedFolders(), [folderA, folderB, folderC]);
    expect(controller.errorMessage, isNull);
    expect(scanner.maximumActive, 1);
  });

  test('an explicit sync after cancelling an active retry waits for the replacement scan', () async {
    store.rejectNextWrite = true;
    await expectLater(
      controller.addLocalFolder(folderB),
      throwsA(isA<StateError>()),
    );
    final gate = _Gate();
    scanner.gates[1] = gate;
    final retrying = controller.syncLocal();
    await gate.entered.future;
    controller.cancelScan();
    final restarting = controller.syncLocal();
    expect(identical(retrying, restarting), isTrue);
    expect(scanner.calls.single.cancelled(), isTrue);
    gate.open();
    await Future.wait([retrying, restarting]);

    expect(repository.scans, [
      [folderA, folderB],
      [folderA, folderB],
    ]);
    expect(repository.commits, [
      {_standalone.id, _folderTrack(folderA).id, _folderTrack(folderB).id},
    ]);
    expect(store.writes, hasLength(2));
    expect(controller.errorMessage, isNull);
    expect(scanner.maximumActive, 1);
  });

  test(
    'local operation permission is revoked by cancel and close between tasks',
    () async {
      final initial = controller.localOperationEpoch;
      expect(controller.isImportingLocal, isFalse);
      expect(controller.isRemovingImportedLocalTracks, isFalse);

      controller.cancelScan();
      final cancelled = controller.localOperationEpoch;
      expect(cancelled, greaterThan(initial));
      await controller.close();
      expect(controller.localOperationEpoch, greaterThan(cancelled));
    },
  );

  test('close during the replacement scan awaits its real writer and preserves standalone rows', () async {
    final first = _Gate();
    final replacement = _Gate();
    scanner.gates[1] = first;
    scanner.gates[2] = replacement;
    final scanning = controller.syncLocal();
    await first.entered.future;
    final adding = controller.addLocalFolder(folderB);
    first.open();
    await replacement.entered.future;
    var closed = false;
    final closing = controller.close().then((_) => closed = true);
    await Future<void>.delayed(Duration.zero);
    expect(closed, isFalse);
    expect(scanner.calls.last.cancelled(), isTrue);
    replacement.open();
    await Future.wait([scanning, adding, closing]);

    expect(closed, isTrue);
    expect(repository.commits, isEmpty);
    expect((await database.getAllTracks()).single.id, _standalone.id);
    expect(scanner.maximumActive, 1);
  });

  test('a concurrent standalone import survives a cancelled source scan and final folder removal', () async {
    final gate = _Gate();
    scanner.gates[1] = gate;
    final scanning = controller.syncLocal();
    await gate.entered.future;
    final newDocument = _standalone.copyWith(
      id: 'local:saf:new-document',
      sourceId: 'content://fixture/tree/music',
      filePath: 'content://fixture/document/new-document',
    );
    final importing = controller.importLocalTracks([newDocument]);
    final removing = controller.removeLocalFolder(folderA);
    gate.open();

    final imported = await importing;
    await Future.wait([scanning, removing]);

    expect(imported.tracks.single.id, newDocument.id);
    final expected = {_standalone.id, newDocument.id};
    expect(controller.rawTracks.map((track) => track.id).toSet(), expected);
    expect(
      (await database.getAllTracks()).map((track) => track.id).toSet(),
      expected,
    );
    expect(controller.localFolders, isEmpty);
  });
}
