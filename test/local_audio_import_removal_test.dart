import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:tuneberth/core/auth/auth_session.dart';
import 'package:tuneberth/core/auth/token_store.dart';
import 'package:tuneberth/core/network/open115_client.dart';
import 'package:tuneberth/core/network/open115_gateway.dart';
import 'package:tuneberth/core/storage/music_database.dart';
import 'package:tuneberth/features/library/data/local_audio_file_import.dart';
import 'package:tuneberth/features/library/data/local_library_scanner.dart';
import 'package:tuneberth/features/library/data/local_metadata_reader.dart';
import 'package:tuneberth/features/library/data/tuneberth_library_repository.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';

void main() {
  late Directory directory;
  late MusicDatabase database;
  late Open115Client client;
  late AuthSession auth;
  late Open115Gateway gateway;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp(
      'tuneberth_import_remove_',
    );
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

  Future<File> audio(String name) async {
    final file = File(p.normalize(p.join(directory.path, name)));
    await file.parent.create(recursive: true);
    return file.writeAsBytes(_waveBytes());
  }

  TuneberthLibraryRepository repository({LocalLibraryScanner? scanner}) =>
      TuneberthLibraryRepository(
        database: database,
        cloudGateway: gateway,
        localScanner:
            scanner ??
            LocalLibraryScanner(metadataReader: LocalMetadataReader()),
      );

  Future<int> saveLinks(List<MusicTrack> tracks) async {
    final playlist = await database.createPlaylist('Saved imports');
    for (final track in tracks) {
      await database.setFavorite(track.id, true);
      await database.addTrackToPlaylist(playlist, track.id);
      await database.recordPlayback(
        track.id,
        positionMs: 42000,
        incrementPlayCount: true,
      );
    }
    return playlist;
  }

  Future<void> expectLinks(Set<String> ids) async {
    expect(await database.getFavoriteIds(), ids);
    expect(
      (await database.getPlaylists()).single.trackIds,
      unorderedEquals(ids),
    );
    expect(
      (await database.getRecentHistory()).map((entry) => entry.trackId),
      unorderedEquals(ids),
    );
    for (final id in ids) {
      expect(await database.getLastPositionMs(id), 42000);
    }
  }

  test(
    'removing an import only deletes its index and saved links, never its file',
    () async {
      final selected = await audio('Selected.wav');
      final retained = await audio('Retained.wav');
      final bytes = await selected.readAsBytes();
      final repo = repository();
      final imported = (await repo.importLocalFiles([
        selected.path,
        retained.path,
      ])).tracks;
      expect(imported, hasLength(2));
      await saveLinks(imported);

      final removed = await repo.removeImportedLocalTracks([
        imported.first.id,
        imported.first.id,
        'local:missing',
      ]);

      expect(removed, {imported.first.id});
      expect(() => removed.add('other'), throwsUnsupportedError);
      expect((await database.getAllTracks()).single.id, imported.last.id);
      await expectLinks({imported.last.id});
      expect(await database.getLastPositionMs(imported.first.id), 0);
      expect(await selected.readAsBytes(), bytes);
      expect(await retained.exists(), isTrue);
      expect(await repo.removeImportedLocalTracks(removed), isEmpty);
    },
  );

  test('ordinary folder, offline and cloud selections are ignored with their links intact', () async {
    final folderFile = await audio('folder/Indexed.wav');
    final repo = repository();
    final folderTracks = await repo.syncLocalFolders([folderFile.parent.path]);
    const offline = MusicTrack(
      id: 'offline:saved',
      sourceId: 'standalone:offline:saved',
      sourceType: MusicSourceType.offline,
      title: 'Offline',
    );
    const cloud = MusicTrack(
      id: '115:saved',
      sourceId: 'standalone:115:saved',
      sourceType: MusicSourceType.cloud115,
      title: 'Cloud',
    );
    await database.upsertTracks([offline, cloud]);
    final tracks = [...folderTracks, offline, cloud];
    await saveLinks(tracks);

    final removed = await repo.removeImportedLocalTracks([
      ...tracks.map((track) => track.id),
      'local:unknown',
      '',
    ]);

    expect(removed, isEmpty);
    expect(
      (await database.getAllTracks()).map((track) => track.id),
      unorderedEquals(tracks.map((track) => track.id)),
    );
    await expectLinks(tracks.map((track) => track.id).toSet());
    expect(await folderFile.exists(), isTrue);
  });

  test(
    'mixed selections remove only selected current standalone local rows',
    () async {
      final folderFile = await audio('folder/Indexed.wav');
      final firstFile = await audio('standalone/First.wav');
      final secondFile = await audio('standalone/Second.wav');
      final repo = repository();
      final folderTrack = (await repo.syncLocalFolders([
        folderFile.parent.path,
      ])).single;
      final imported = (await repo.importLocalFiles([
        firstFile.path,
        secondFile.path,
      ])).tracks;
      const offline = MusicTrack(
        id: 'offline:retained',
        sourceId: 'downloads',
        sourceType: MusicSourceType.offline,
        title: 'Offline',
      );
      await database.upsertTracks([offline]);
      await saveLinks([folderTrack, ...imported, offline]);

      final removed = await repo.removeImportedLocalTracks([
        offline.id,
        folderTrack.id,
        imported.last.id,
        'missing',
        imported.last.id,
      ]);

      final remaining = {folderTrack.id, imported.first.id, offline.id};
      expect(removed, {imported.last.id});
      expect(
        (await database.getAllTracks()).map((track) => track.id),
        unorderedEquals(remaining),
      );
      await expectLinks(remaining);
      expect(await secondFile.exists(), isTrue);
    },
  );

  for (var cancelAt = 1; cancelAt <= 4; cancelAt++) {
    test(
      'cancellation checkpoint $cancelAt preserves the entire library and links',
      () async {
        final file = await audio('Selected.wav');
        final repo = repository();
        final imported = (await repo.importLocalFiles([file.path]))
            .tracks
            .single;
        await saveLinks([imported]);
        var checks = 0;

        final removed = await repo.removeImportedLocalTracks([
          imported.id,
        ], isCancelled: () => ++checks >= cancelAt);

        expect(removed, isEmpty);
        expect(checks, cancelAt);
        expect((await database.getAllTracks()).single.id, imported.id);
        await expectLinks({imported.id});
        expect(await file.exists(), isTrue);
      },
    );
  }

  test('a late cancellation reports the actual committed deletion', () async {
    final file = await audio('Selected.wav');
    final repo = repository();
    final imported = (await repo.importLocalFiles([file.path])).tracks.single;
    await saveLinks([imported]);
    var checks = 0;
    var cancelled = false;

    final removed = await repo.removeImportedLocalTracks(
      [imported.id],
      isCancelled: () {
        if (++checks == 4) scheduleMicrotask(() => cancelled = true);
        return cancelled;
      },
    );

    expect(cancelled, isTrue);
    expect(removed, {imported.id});
    expect(await database.getAllTracks(), isEmpty);
    await expectLinks({});
    expect(await file.exists(), isTrue);
  });

  test(
    'queued removal reads an earlier import only after it commits',
    () async {
      final first = await audio('First.wav');
      final second = await audio('Second.wav');
      final scanner = _GatedScanner();
      final repo = repository(scanner: scanner);
      final firstId = LocalLibraryScanner.stableIdForPath(first.path);
      final importing = repo.importLocalFiles([first.path]);
      final pending = <Future<void>>[];
      addTearDown(() async {
        scanner.releaseIfNeeded();
        await importing;
        await Future.wait(pending);
      });
      await scanner.started.future;
      final removing = repo.removeImportedLocalTracks([firstId]);
      final importingSecond = repo.importLocalFiles([second.path]);
      pending.addAll([removing.then((_) {}), importingSecond.then((_) {})]);

      scanner.releaseIfNeeded();
      expect((await importing).tracks.single.id, firstId);
      expect(await removing, {firstId});
      final secondId = (await importingSecond).tracks.single.id;

      expect((await database.getAllTracks()).single.id, secondId);
      expect(await first.exists(), isTrue);
      expect(await second.exists(), isTrue);
    },
  );

  test(
    'a preceding folder scan cannot restore a queued removed import',
    () async {
      final selected = await audio('folder/Selected.wav');
      final folderOnly = await audio('folder/Folder only.wav');
      final scanner = _GatedScanner(gateFolders: true);
      final repo = repository(scanner: scanner);
      final imported = (await repo.importLocalFiles([selected.path]))
          .tracks
          .single;
      final scanning = repo.syncLocalFolders([selected.parent.path]);
      Future<Set<String>>? removing;
      addTearDown(() async {
        scanner.releaseIfNeeded();
        await scanning;
        await removing;
      });
      await scanner.started.future;
      removing = repo.removeImportedLocalTracks([imported.id]);

      scanner.releaseIfNeeded();
      await scanning;
      expect(await removing, {imported.id});

      expect(
        (await database.getAllTracks()).single.id,
        LocalLibraryScanner.stableIdForPath(folderOnly.path),
      );
      expect(await selected.exists(), isTrue);
    },
  );

  test(
    'a folder removal queued after deletion does not reinsert its old snapshot',
    () async {
      final first = await audio('First.wav');
      final second = await audio('Second.wav');
      final repo = repository();
      final imported = (await repo.importLocalFiles([first.path, second.path]))
          .tracks;
      await saveLinks(imported);

      final removing = repo.removeImportedLocalTracks([imported.first.id]);
      final scanning = repo.syncLocalFolders([]);
      expect(await removing, {imported.first.id});
      await scanning;

      expect((await database.getAllTracks()).single.id, imported.last.id);
      await expectLinks({imported.last.id});
      expect(await first.exists(), isTrue);
    },
  );

  test('IDs are snapshotted before queueing even when the caller changes its selection', () async {
    final selected = await audio('Selected.wav');
    final blocking = await audio('Blocking.wav');
    final scanner = _GatedScanner();
    final repo = repository(scanner: scanner);
    final selectedId = LocalLibraryScanner.stableIdForPath(selected.path);
    // The first call opens the gate; queue all subsequent writes behind it.
    final importing = repo.importLocalFiles([selected.path, blocking.path]);
    Future<Set<String>>? removing;
    addTearDown(() async {
      scanner.releaseIfNeeded();
      await importing;
      await removing;
    });
    await scanner.started.future;
    final ids = [selectedId];
    removing = repo.removeImportedLocalTracks(ids);
    ids
      ..clear()
      ..add(LocalLibraryScanner.stableIdForPath(blocking.path));

    scanner.releaseIfNeeded();
    await importing;
    expect(await removing, {selectedId});
    expect((await database.getAllTracks()).single.filePath, blocking.path);
  });

  test(
    'cancelling a queued removal preserves preceding imported tracks and links',
    () async {
      final saved = await audio('Saved.wav');
      final selected = await audio('Selected.wav');
      final initial = (await repository().importLocalFiles([saved.path]))
          .tracks
          .single;
      await saveLinks([initial]);
      final scanner = _GatedScanner();
      final repo = repository(scanner: scanner);
      final importing = repo.importLocalFiles([selected.path]);
      Future<Set<String>>? removing;
      addTearDown(() async {
        scanner.releaseIfNeeded();
        await importing;
        await removing;
      });
      await scanner.started.future;
      var cancelled = false;
      removing = repo.removeImportedLocalTracks([
        initial.id,
      ], isCancelled: () => cancelled);
      cancelled = true;
      scanner.releaseIfNeeded();
      final imported = (await importing).tracks.single;

      expect(await removing, isEmpty);
      expect(
        (await database.getAllTracks()).map((track) => track.id),
        unorderedEquals([initial.id, imported.id]),
      );
      await expectLinks({initial.id});
    },
  );

  test(
    'an earlier failed scan does not prevent a later queued removal',
    () async {
      final file = await audio('Selected.wav');
      final repo = repository();
      final imported = (await repo.importLocalFiles([file.path])).tracks.single;
      final failure = expectLater(
        repo.syncLocalFolders([p.join(directory.path, 'missing')]),
        throwsA(isA<FileSystemException>()),
      );
      final removing = repo.removeImportedLocalTracks([imported.id]);

      await failure;
      expect(await removing, {imported.id});
      expect(await database.getAllTracks(), isEmpty);
      expect(await file.exists(), isTrue);
    },
  );

  test('storage failures propagate a safe error rather than a false successful removal', () async {
    final repo = repository();
    await database.close();

    await expectLater(
      repo.removeImportedLocalTracks(['local:saved']),
      throwsA(
        isA<StateError>().having(
          (error) => error.message,
          'message',
          allOf(contains('移除本地导入失败'), isNot(contains(directory.path))),
        ),
      ),
    );
  });
}

class _GatedScanner extends LocalLibraryScanner {
  _GatedScanner({this.gateFolders = false})
    : super(metadataReader: LocalMetadataReader());

  final bool gateFolders;
  final started = Completer<void>();
  final release = Completer<void>();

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

Uint8List _waveBytes() {
  final bytes = Uint8List(48);
  bytes.setRange(0, 4, 'RIFF'.codeUnits);
  bytes.setRange(8, 12, 'WAVE'.codeUnits);
  bytes.setRange(12, 16, 'fmt '.codeUnits);
  bytes.setRange(36, 40, 'data'.codeUnits);
  final data = ByteData.sublistView(bytes);
  data.setUint32(4, 40, Endian.little);
  data.setUint32(16, 16, Endian.little);
  data.setUint16(20, 1, Endian.little);
  data.setUint16(22, 1, Endian.little);
  data.setUint32(24, 44100, Endian.little);
  data.setUint32(28, 88200, Endian.little);
  data.setUint16(32, 2, Endian.little);
  data.setUint16(34, 16, Endian.little);
  data.setUint32(40, 4, Endian.little);
  return bytes;
}
