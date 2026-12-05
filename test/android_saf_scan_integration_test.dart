import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/app/app_dependencies.dart';
import 'package:tuneberth/core/storage/music_database.dart';
import 'package:tuneberth/features/library/data/android_saf_library.dart';
import 'package:tuneberth/features/library/data/local_library_scanner.dart';
import 'package:tuneberth/features/library/data/local_metadata_reader.dart';
import 'package:tuneberth/features/library/data/local_path_identity.dart';
import 'package:tuneberth/features/library/data/tuneberth_library_repository.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';

const _tree = 'content://test.documents/tree/Music%3ARoot';
const _document =
    'content://test.documents/tree/Music%3ARoot/document/Music%3ARoot%2FSong.MP3';
const _channel = MethodChannel(AndroidSafLibrary.channelName);

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  late AndroidSafLibrary saf;
  late AppDependencies deps;
  late TuneberthLibraryRepository repo;
  late Object? response;
  var error = '';
  setUp(() async {
    response = [
      {
        'uri': _document,
        'documentId': 'Music:Root/Song.MP3',
        'name': 'Song.MP3',
        'size': 1024,
        'modifiedMillis': 1000000,
        'sha1': '0123456789abcdef0123456789abcdef01234567',
        'lyrics': '[00:01.00]Song',
        'metadataLoaded': true,
      },
    ];
    error = '';
    binding.defaultBinaryMessenger.setMockMethodCallHandler(_channel, (
      call,
    ) async {
      if (call.method == 'scanTree') {
        if (error.isNotEmpty) {
          throw PlatformException(code: error, message: 'Unavailable');
        }
        return response;
      }
      return null;
    });
    saf = AndroidSafLibrary();
    deps = AppDependencies.createInMemory(
      database: await MusicDatabase.openInMemory(),
    );
    repo = TuneberthLibraryRepository(
      database: deps.database!,
      cloudGateway: deps.open115Gateway,
      localScanner: LocalLibraryScanner(
        metadataReader: LocalMetadataReader(),
        safLibrary: saf,
      ),
    );
  });
  tearDown(() async {
    await deps.dispose();
    await saf.dispose();
    binding.defaultBinaryMessenger.setMockMethodCallHandler(_channel, null);
  });

  test('content roots remain opaque on Windows and POSIX', () {
    expect(LocalPathIdentity.normalize(_tree, windows: true), _tree);
    expect(LocalPathIdentity.normalize(_document, windows: false), _document);
    expect(
      LocalPathIdentity.samePath(_document, _document.toLowerCase()),
      isFalse,
    );
  });
  test('SAF tree scans reach SQLite with exact document identity and relationships', () async {
    final tracks = await repo.syncLocalFolders([_tree]);
    final track = tracks.single;
    expect(track.filePath, _document);
    expect(track.sourceId, _tree);
    expect(track.fileModifiedMicros, 1000000000);
    await repo.setFavorite(track.id, true);
    final playlist = await repo.createPlaylist('SAF');
    await repo.addTrackToPlaylist(playlist, track.id);
    await repo.syncLocalFolders([_tree]);
    expect(await repo.getFavoriteIds(), {track.id});
    expect((await repo.getPlaylists()).single.trackIds, [track.id]);
  });
  for (final code in ['GRANT_DENIED', 'SOURCE_UNAVAILABLE', 'SCAN_CANCELLED']) {
    test('$code preserves tracks and related user data', () async {
      final track = (await repo.syncLocalFolders([_tree])).single;
      await repo.setFavorite(track.id, true);
      error = code;
      await expectLater(
        repo.syncLocalFolders([_tree]),
        throwsA(
          isA<LocalLibraryScanException>().having(
            (e) => e.isCancelled,
            'cancelled',
            code == 'SCAN_CANCELLED',
          ),
        ),
      );
      expect((await repo.loadAllRawTracks()).single.id, track.id);
      expect(await repo.getFavoriteIds(), {track.id});
      expect(
        (await repo.loadAllRawTracks()).single.sourceType,
        MusicSourceType.local,
      );
    });
  }
}
