import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:tuneberth/core/auth/auth_session.dart';
import 'package:tuneberth/core/auth/token_store.dart';
import 'package:tuneberth/core/network/open115_client.dart';
import 'package:tuneberth/core/network/open115_exception.dart';
import 'package:tuneberth/core/network/open115_gateway.dart';
import 'package:tuneberth/core/storage/music_database.dart';
import 'package:tuneberth/features/library/data/local_content_hasher.dart';
import 'package:tuneberth/features/library/data/local_library_scanner.dart';
import 'package:tuneberth/features/library/data/local_metadata_reader.dart';
import 'package:tuneberth/features/library/data/tuneberth_library_repository.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';

const _localTrack = MusicTrack(
  id: 'local:existing',
  sourceId: '/music',
  sourceType: MusicSourceType.local,
  title: 'Existing local track',
);
const _cloudTrack = MusicTrack(
  id: '115:existing',
  sourceId: 'existing',
  sourceType: MusicSourceType.cloud115,
  title: 'Existing cloud track',
);

void main() {
  late MusicDatabase database;
  late Directory temporaryDirectory;
  late int playlistId;

  setUp(() async {
    database = await MusicDatabase.openInMemory();
    temporaryDirectory = await Directory.systemTemp.createTemp(
      'tuneberth_scan_safety_',
    );
    await database.upsertTracks([_localTrack, _cloudTrack]);
    playlistId = await database.createPlaylist('Saved music');
    for (final track in [_localTrack, _cloudTrack]) {
      await database.setFavorite(track.id, true);
      await database.addTrackToPlaylist(playlistId, track.id);
      await database.recordPlayback(
        track.id,
        positionMs: 42000,
        incrementPlayCount: true,
      );
    }
  });

  tearDown(() async {
    await database.close();
    await temporaryDirectory.delete(recursive: true);
  });

  Future<void> expectSavedLibrary() async {
    expect(
      (await database.getAllTracks()).map((track) => track.id),
      unorderedEquals([_localTrack.id, _cloudTrack.id]),
    );
    expect(await database.getFavoriteIds(), {_localTrack.id, _cloudTrack.id});
    expect((await database.getPlaylists()).single.trackIds, [
      _localTrack.id,
      _cloudTrack.id,
    ]);
    for (final track in [_localTrack, _cloudTrack]) {
      expect(await database.getLastPositionMs(track.id), 42000);
    }
    expect(
      (await database.getRecentHistory()).map((entry) => entry.playCount),
      [1, 1],
    );
  }

  test(
    'cancelling before a local scan preserves tracks and saved state',
    () async {
      final repository = _repository(database);
      await expectLater(
        repository.syncLocalFolders([], isCancelled: () => true),
        throwsA(isA<LocalLibraryScanException>()),
      );
      await expectSavedLibrary();
    },
  );

  test(
    'cancelling at final progress does not commit a partial local scan',
    () async {
      await File(p.join(temporaryDirectory.path, 'new.mp3'))
          .writeAsBytes([1, 2, 3]);
      var cancelled = false;
      final repository = _repository(database);
      await expectLater(
        repository.syncLocalFolders(
          [temporaryDirectory.path],
          onProgress: (_, _) => cancelled = true,
          isCancelled: () => cancelled,
        ),
        throwsA(isA<LocalLibraryScanException>()),
      );
      await expectSavedLibrary();
    },
  );

  test(
    'missing configured directory aborts synchronization without deletion',
    () async {
      await File(p.join(temporaryDirectory.path, 'new.mp3'))
          .writeAsBytes([1, 2, 3]);
      final repository = _repository(database);
      await expectLater(
        repository.syncLocalFolders([
          temporaryDirectory.path,
          p.join(temporaryDirectory.path, 'unavailable'),
        ]),
        throwsA(isA<FileSystemException>()),
      );
      await expectSavedLibrary();
    },
  );

  test(
    'a file access failure aborts synchronization without deletion',
    () async {
      await File(p.join(temporaryDirectory.path, 'new.mp3'))
          .writeAsBytes([1, 2, 3]);
      final repository = _repository(
        database,
        scanner: LocalLibraryScanner(metadataReader: _FailingMetadataReader()),
      );
      await expectLater(
        repository.syncLocalFolders([temporaryDirectory.path]),
        throwsA(isA<FileSystemException>()),
      );
      await expectSavedLibrary();
    },
  );

  test(
    'cancelling content hashing preserves the complete saved library',
    () async {
      await File(p.join(temporaryDirectory.path, 'new.mp3'))
          .writeAsBytes(List<int>.filled(100, 7));
      var cancelled = false;
      final repository = _repository(
        database,
        scanner: LocalLibraryScanner(
          metadataReader: LocalMetadataReader(),
          contentHasher: _CancellingHasher(() => cancelled = true),
        ),
      );
      await expectLater(
        repository.syncLocalFolders([
          temporaryDirectory.path,
        ], isCancelled: () => cancelled),
        throwsA(isA<LocalLibraryScanException>()),
      );
      await expectSavedLibrary();
    },
  );

  test(
    'content read failures preserve tracks, favorites, playlists and history',
    () async {
      await File(p.join(temporaryDirectory.path, 'new.mp3'))
          .writeAsBytes([1, 2, 3]);
      final repository = _repository(
        database,
        scanner: LocalLibraryScanner(
          metadataReader: LocalMetadataReader(),
          contentHasher: _FailingHasher(),
        ),
      );
      await expectLater(
        repository.syncLocalFolders([temporaryDirectory.path]),
        throwsA(isA<FileSystemException>()),
      );
      await expectSavedLibrary();
    },
  );

  test(
    'repository rechecks cancellation after a local scanner returns',
    () async {
      var cancelled = false;
      final repository = _repository(
        database,
        scanner: _StubScanner(() async {
          cancelled = true;
          return [];
        }),
      );
      await expectLater(
        repository.syncLocalFolders([
          temporaryDirectory.path,
        ], isCancelled: () => cancelled),
        throwsA(isA<LocalLibraryScanException>()),
      );
      await expectSavedLibrary();
    },
  );

  test(
    'repository rechecks cancellation after the final cloud directory',
    () async {
      var cancelled = false;
      final repository = _repository(
        database,
        cloudScan: () async {
          cancelled = true;
          return [];
        },
      );
      await expectLater(
        repository.syncCloudDirectory('0', isCancelled: () => cancelled),
        throwsA(
          isA<Open115Exception>().having(
            (error) => error.kind,
            'kind',
            Open115ErrorKind.cancelled,
          ),
        ),
      );
      await expectSavedLibrary();
    },
  );

  test('a complete empty local scan removes stale local tracks only', () async {
    final repository = _repository(database);
    expect(
      await repository.syncLocalFolders([temporaryDirectory.path]),
      isEmpty,
    );
    expect((await database.getAllTracks()).single.id, _cloudTrack.id);
    expect(await database.getFavoriteIds(), {_cloudTrack.id});
    expect((await database.getPlaylists()).single.trackIds, [_cloudTrack.id]);
    expect((await database.getRecentHistory()).single.trackId, _cloudTrack.id);
  });

  test(
    'removing every configured folder intentionally clears local tracks',
    () async {
      final repository = _repository(database);
      expect(await repository.syncLocalFolders([]), isEmpty);
      expect((await database.getAllTracks()).single.id, _cloudTrack.id);
    },
  );

  test(
    'path-based ID migration retains saved state during a full sync',
    () async {
      final filePath = p.join(temporaryDirectory.path, 'Song.flac');
      final legacy = _localTrack.copyWith(filePath: filePath);
      await database.upsertTracks([legacy]);
      final replacement = legacy.copyWith(id: 'local:case-sensitive-identity');
      final repository = _repository(
        database,
        scanner: _StubScanner(() async => [replacement]),
      );

      await repository.syncLocalFolders([temporaryDirectory.path]);

      expect(await database.getTrackById(legacy.id), isNull);
      expect((await database.getTrackById(replacement.id))?.filePath, filePath);
      expect(await database.getFavoriteIds(), {replacement.id, _cloudTrack.id});
      expect((await database.getPlaylists()).single.trackIds, [
        replacement.id,
        _cloudTrack.id,
      ]);
      expect(await database.getLastPositionMs(replacement.id), 42000);
      expect(
        (await database.getRecentHistory())
            .firstWhere((entry) => entry.trackId == replacement.id)
            .playCount,
        1,
      );
    },
  );
}

TuneberthLibraryRepository _repository(
  MusicDatabase database, {
  LocalLibraryScanner? scanner,
  Future<List<MusicTrack>> Function()? cloudScan,
}) {
  final client = Open115Client();
  final auth = AuthSession(tokenStore: InMemoryTokenStore(), client: client);
  addTearDown(auth.dispose);
  addTearDown(client.dispose);
  final gateway = cloudScan == null
      ? Open115Gateway(authSession: auth, client: client)
      : _StubCloudGateway(auth, client, cloudScan);
  return TuneberthLibraryRepository(
    database: database,
    cloudGateway: gateway,
    localScanner:
        scanner ?? LocalLibraryScanner(metadataReader: LocalMetadataReader()),
  );
}

class _FailingMetadataReader extends LocalMetadataReader {
  @override
  Future<MusicTrack> readTrack({
    required File file,
    required String stableId,
    required String sourceId,
    required int fileSize,
    required int modifiedAt,
    String sha1Digest = '',
  }) async {
    throw FileSystemException('Access denied', file.path);
  }
}

class _CancellingHasher extends LocalContentHasher {
  _CancellingHasher(this.cancel) : super(chunkSize: 4);

  final void Function() cancel;

  @override
  Future<String> hashFile(File file, {void Function()? checkCancelled}) {
    var checks = 0;
    return super.hashFile(
      file,
      checkCancelled: () {
        if (++checks == 6) cancel();
        checkCancelled?.call();
      },
    );
  }
}

class _FailingHasher extends LocalContentHasher {
  @override
  Future<String> hashFile(File file, {void Function()? checkCancelled}) async {
    throw FileSystemException('Read denied', file.path);
  }
}

class _StubScanner extends LocalLibraryScanner {
  _StubScanner(this.onScan) : super(metadataReader: LocalMetadataReader());

  final Future<List<MusicTrack>> Function() onScan;

  @override
  Future<List<MusicTrack>> scanFolders(
    List<String> folders, {
    Map<String, MusicTrack> existingById = const {},
    void Function(int scannedFiles, int totalFound)? onProgress,
    bool Function()? isCancelled,
  }) => onScan();
}

class _StubCloudGateway extends Open115Gateway {
  _StubCloudGateway(AuthSession auth, Open115Client client, this.onScan)
    : super(authSession: auth, client: client);

  final Future<List<MusicTrack>> Function() onScan;

  @override
  Future<List<MusicTrack>> listTracksWithProgress(
    String directoryId, {
    void Function(int scannedFolders, int foundTracks)? onProgress,
    bool Function()? isCancelled,
  }) => onScan();
}
