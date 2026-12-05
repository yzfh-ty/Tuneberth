import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/core/auth/auth_session.dart';
import 'package:tuneberth/core/auth/token_store.dart';
import 'package:tuneberth/core/network/open115_client.dart';
import 'package:tuneberth/core/network/open115_gateway.dart';
import 'package:tuneberth/core/storage/music_database.dart';
import 'package:tuneberth/features/library/data/local_library_scanner.dart';
import 'package:tuneberth/features/library/data/local_metadata_reader.dart';
import 'package:tuneberth/features/library/data/tuneberth_library_repository.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/library/presentation/library_controller.dart';

const _cloud = MusicTrack(
  id: '115:one',
  sourceId: 'one',
  sourceType: MusicSourceType.cloud115,
  title: 'Filename fallback',
  fileName: 'fallback.flac',
  extension: 'flac',
  sha1: 'sha1-one',
  fileSize: 128 * 1024 * 1024,
  modifiedAt: 10,
);
const _local = MusicTrack(
  id: 'local:one',
  sourceId: '/local',
  sourceType: MusicSourceType.local,
  title: 'Local tags',
);

MusicTrack _enriched(MusicTrack track, [String title = 'Embedded title']) =>
    track.copyWith(
      title: title,
      artist: 'Embedded artist',
      lyrics: '[00:01.00]Embedded lyric',
      metadataLoaded: true,
    );

void main() {
  late MusicDatabase database;
  late Open115Client client;
  late _MutableAuthSession auth;
  late _MetadataGateway gateway;
  late TuneberthLibraryRepository repository;
  late List<_PendingMetadata> pendingReads;
  late List<LibraryController> controllers;

  setUp(() async {
    database = await MusicDatabase.openInMemory();
    pendingReads = [];
    controllers = [];
    client = Open115Client();
    auth = _MutableAuthSession(client);
    gateway = _MetadataGateway(auth, client);
    repository = TuneberthLibraryRepository(
      database: database,
      cloudGateway: gateway,
      localScanner: LocalLibraryScanner(metadataReader: LocalMetadataReader()),
    );
    await database.upsertTracks([_cloud, _local]);
  });

  tearDown(() async {
    for (final pending in pendingReads) {
      if (!pending.finish.isCompleted) pending.finish.complete();
    }
    await Future.wait(controllers.map((controller) => controller.close()));
    gateway.dispose();
    auth.dispose();
    client.dispose();
    await database.close();
  });

  LibraryController controller() {
    final value = LibraryController(authSession: auth, repository: repository);
    controllers.add(value);
    return value;
  }

  _PendingMetadata pendingMetadata() {
    final value = _PendingMetadata();
    pendingReads.add(value);
    return value;
  }

  test(
    'directory sync commits independently and enrichment retains saved state',
    () async {
      await database.setFavorite(_cloud.id, true);
      final playlist = await database.createPlaylist('Saved songs');
      await database.addTrackToPlaylist(playlist, _cloud.id);
      await database.recordPlayback(_cloud.id, positionMs: 1234);

      final scanned = await repository.syncCloudDirectory('0');
      expect(scanned.single.metadataLoaded, isFalse);
      expect(gateway.enrichCalls, 0);
      final updated = await repository.enrichCloudMetadata();

      expect(updated, 1);
      final saved = await database.getTrackById(_cloud.id);
      expect(saved?.title, 'Embedded title');
      expect(saved?.lyrics, contains('Embedded lyric'));
      expect(saved?.fileSize, _cloud.fileSize);
      expect((await database.getTrackById(_local.id))?.title, _local.title);
      expect(await database.getFavoriteIds(), {_cloud.id});
      expect((await database.getPlaylists()).single.trackIds, [_cloud.id]);
      expect(await database.getLastPositionMs(_cloud.id), 1234);
    },
  );

  test(
    'a failed metadata read preserves that row and continues the batch',
    () async {
      final another = _cloud.copyWith(id: '115:two', sourceId: 'two');
      await database.upsertTracks([another]);
      gateway.onEnrich = (track, _) async {
        if (track.id == _cloud.id) {
          throw StateError('https://cdn.invalid/?token=PRIVATE');
        }
        return _enriched(track);
      };

      expect(await repository.enrichCloudMetadata(), 1);
      expect((await database.getTrackById(_cloud.id))?.metadataLoaded, isFalse);
      expect((await database.getTrackById(another.id))?.metadataLoaded, isTrue);
      expect((await database.getAllTracks()), hasLength(3));
    },
  );

  test(
    'unchanged files retain local artwork during a directory rescan',
    () async {
      final cached = _enriched(_cloud).copyWith(
        coverPath: 'C:/isolated/cloud.png',
        artwork: Uri.file('C:/isolated/cloud.png'),
      );
      await database.upsertTracks([cached]);

      final refreshed = (await repository.syncCloudDirectory('0')).single;
      expect(refreshed.title, cached.title);
      expect(refreshed.coverPath, cached.coverPath);
      expect(refreshed.artwork, cached.artwork);
    },
  );

  test(
    'a changed content hash invalidates tags even with the same size and mtime',
    () async {
      await database.upsertTracks([_enriched(_cloud)]);
      gateway.listed = [_cloud.copyWith(sha1: 'different-content')];

      final refreshed = (await repository.syncCloudDirectory('0')).single;
      expect(refreshed.metadataLoaded, isFalse);
      expect(refreshed.title, _cloud.title);
    },
  );

  test(
    'cancelling a pending read leaves all existing rows unchanged',
    () async {
      final pending = pendingMetadata();
      gateway.onEnrich = pending.read;
      var cancelled = false;
      final task = repository.enrichCloudMetadata(isCancelled: () => cancelled);
      await pending.started.future;
      cancelled = true;
      expect(pending.isCancelled(), isTrue);
      pending.finish.complete();

      expect(await task, 0);
      expect((await database.getTrackById(_cloud.id))?.title, _cloud.title);
      expect((await database.getAllTracks()), hasLength(2));
    },
  );

  test('clear during a delayed read cannot resurrect a cloud row', () async {
    final pending = pendingMetadata();
    gateway.onEnrich = pending.read;
    final task = repository.enrichCloudMetadata();
    await pending.started.future;
    await repository.clearCloudTracks();
    expect(pending.isCancelled(), isTrue);
    pending.finish.complete();

    expect(await task, 0);
    expect(await database.getTrackById(_cloud.id), isNull);
    expect((await database.getAllTracks()).single.id, _local.id);
  });

  test('new directory snapshot invalidates a delayed metadata batch', () async {
    final pending = pendingMetadata();
    gateway.onEnrich = pending.read;
    final task = repository.enrichCloudMetadata();
    await pending.started.future;
    gateway.listed = [
      _cloud.copyWith(title: 'Changed file', sha1: 'sha1-new', modifiedAt: 11),
    ];
    await repository.syncCloudDirectory('other-folder');
    pending.finish.complete();

    expect(await task, 0);
    final saved = await database.getTrackById(_cloud.id);
    expect(saved?.title, 'Changed file');
    expect(saved?.sha1, 'sha1-new');
    expect(saved?.metadataLoaded, isFalse);
  });

  test('account changes invalidate a delayed metadata batch', () async {
    final pending = pendingMetadata();
    gateway.onEnrich = pending.read;
    final task = repository.enrichCloudMetadata();
    await pending.started.future;
    auth.changeAccount();
    expect(pending.isCancelled(), isTrue);
    pending.finish.complete();

    expect(await task, 0);
    expect((await database.getTrackById(_cloud.id))?.title, _cloud.title);
  });

  test(
    'conditional metadata update rejects changed or deleted fingerprints',
    () async {
      await database.upsertTracks([_cloud.copyWith(sha1: 'replaced')]);
      expect(
        await database.updateCloudMetadataIfUnchanged(
          _cloud,
          _enriched(_cloud),
        ),
        isFalse,
      );
      expect((await database.getTrackById(_cloud.id))?.sha1, 'replaced');
      await database.deleteTracksBySource(MusicSourceType.cloud115);
      expect(
        await database.updateCloudMetadataIfUnchanged(
          _cloud,
          _enriched(_cloud),
        ),
        isFalse,
      );
      expect(await database.getTrackById(_cloud.id), isNull);
    },
  );

  test(
    'queued metadata and source writes recheck cancellation in transaction',
    () async {
      expect(
        await database.updateCloudMetadataIfUnchanged(
          _cloud,
          _enriched(_cloud),
          isCancelled: () => true,
        ),
        isFalse,
      );
      var checks = 0;
      await database.syncTracksForSource(
        MusicSourceType.cloud115,
        const [],
        isCancelled: () => ++checks >= 2,
      );

      expect((await database.getTrackById(_cloud.id))?.title, _cloud.title);
      expect((await database.getAllTracks()), hasLength(2));
    },
  );

  test(
    'a later metadata request supersedes an earlier pending batch',
    () async {
      final pending = pendingMetadata();
      gateway.onEnrich = pending.read;
      final older = repository.enrichCloudMetadata();
      await pending.started.future;
      gateway.onEnrich = (track, _) async => _enriched(track, 'Latest tags');

      expect(await repository.enrichCloudMetadata(), 1);
      pending.finish.complete();
      expect(await older, 0);
      expect((await database.getTrackById(_cloud.id))?.title, 'Latest tags');
    },
  );

  test(
    'controller finishes directory sync before optional metadata completes',
    () async {
      final pending = pendingMetadata();
      gateway.onEnrich = pending.read;
      final library = controller();
      await library.syncCloud();
      await pending.started.future;

      expect(library.isScanningCloud, isFalse);
      expect(library.isEnrichingCloudMetadata, isTrue);
      expect(
        library.rawTracks.firstWhere((track) => track.isCloud).title,
        _cloud.title,
      );
      final finished = Completer<void>();
      library.addListener(() {
        if (!library.isEnrichingCloudMetadata && !finished.isCompleted) {
          finished.complete();
        }
      });
      pending.finish.complete();
      await finished.future;

      expect(library.errorMessage, isNull);
      expect(
        library.rawTracks.firstWhere((track) => track.isCloud).title,
        'Embedded title',
      );
    },
  );

  test(
    'controller cancellation and close prevent late writes or notifications',
    () async {
      final pending = pendingMetadata();
      gateway.onEnrich = pending.read;
      final library = controller();
      library.seedTracksForTesting([_cloud, _local]);
      var notifications = 0;
      library.addListener(() => notifications++);
      final task = library.enrichCloudMetadata();
      await pending.started.future;
      library.cancelScan();
      expect(library.isEnrichingCloudMetadata, isFalse);
      expect(library.scanStatus, isNull);
      final closing = library.close();
      final atClose = notifications;
      pending.finish.complete();
      await task;
      await closing;

      expect(notifications, atClose);
      expect(library.errorMessage, isNull);
      expect((await database.getTrackById(_cloud.id))?.metadataLoaded, isFalse);
    },
  );

  test(
    'restored connection enriches cached tracks without a directory rescan',
    () async {
      auth.connected = false;
      final pending = pendingMetadata();
      gateway.onEnrich = pending.read;
      final library = controller();
      await library.initialize();
      expect(gateway.enrichCalls, 0);
      final finished = Completer<void>();
      library.addListener(() {
        if (library.rawTracks.any((track) => track.metadataLoaded) &&
            !library.isEnrichingCloudMetadata &&
            !finished.isCompleted) {
          finished.complete();
        }
      });
      auth.connect();
      await pending.started.future;
      pending.finish.complete();
      await finished.future;

      expect(gateway.listCalls, 0);
      expect((await database.getTrackById(_cloud.id))?.metadataLoaded, isTrue);
    },
  );
}

class _MutableAuthSession extends AuthSession {
  _MutableAuthSession(Open115Client client)
    : super(tokenStore: InMemoryTokenStore(), client: client);

  bool connected = true;
  int epoch = 0;

  @override
  bool get isConnected => connected;

  @override
  int get sessionEpoch => epoch;

  void changeAccount() {
    epoch++;
    notifyListeners();
  }

  void connect() {
    connected = true;
    notifyListeners();
  }
}

class _PendingMetadata {
  final started = Completer<void>();
  final finish = Completer<void>();
  bool Function() isCancelled = () => false;

  Future<MusicTrack> read(MusicTrack track, bool Function()? cancelled) async {
    isCancelled = cancelled ?? () => false;
    started.complete();
    await finish.future;
    return _enriched(track);
  }
}

class _MetadataGateway extends Open115Gateway {
  _MetadataGateway(AuthSession auth, Open115Client client)
    : super(authSession: auth, client: client);

  List<MusicTrack> listed = [_cloud];
  int listCalls = 0;
  int enrichCalls = 0;
  Future<MusicTrack> Function(MusicTrack, bool Function()?) onEnrich = (
    track,
    _,
  ) async => _enriched(track);

  @override
  Future<List<MusicTrack>> listTracksWithProgress(
    String directoryId, {
    void Function(int scannedFolders, int foundTracks)? onProgress,
    bool Function()? isCancelled,
  }) async {
    listCalls++;
    onProgress?.call(1, listed.length);
    return listed;
  }

  @override
  Future<MusicTrack> enrichTrack(
    MusicTrack track, {
    bool Function()? isCancelled,
  }) {
    enrichCalls++;
    return onEnrich(track, isCancelled);
  }
}
