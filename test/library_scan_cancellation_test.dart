import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/core/auth/auth_session.dart';
import 'package:tuneberth/core/auth/token_store.dart';
import 'package:tuneberth/core/network/open115_client.dart';
import 'package:tuneberth/core/network/open115_exception.dart';
import 'package:tuneberth/core/network/open115_gateway.dart';
import 'package:tuneberth/core/storage/music_database.dart';
import 'package:tuneberth/features/library/data/local_library_scanner.dart';
import 'package:tuneberth/features/library/data/local_metadata_reader.dart';
import 'package:tuneberth/features/library/data/tuneberth_library_repository.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/library/presentation/library_controller.dart';

void main() {
  late MusicDatabase database;
  late Open115Client client;
  late AuthSession auth;
  late _ControlledRepository repository;
  late LibraryController controller;
  late List<Future<void>> tasks;

  setUp(() async {
    database = await MusicDatabase.openInMemory();
    client = Open115Client();
    auth = _ConnectedAuthSession(client: client);
    repository = _ControlledRepository(
      database: database,
      gateway: Open115Gateway(authSession: auth, client: client),
    );
    controller = LibraryController(authSession: auth, repository: repository);
    tasks = [];
  });

  tearDown(() async {
    repository.local.release();
    repository.cloud.release();
    await Future.wait(tasks);
    controller.dispose();
    auth.dispose();
    client.dispose();
    await database.close();
  });

  Future<void> startLocal() {
    tasks.add(controller.syncLocal());
    return repository.local.started.future;
  }

  Future<void> startCloud() {
    tasks.add(controller.syncCloud());
    return repository.cloud.started.future;
  }

  test('starting cloud cannot reset an already cancelled local scan', () async {
    await startLocal();
    controller.cancelScan();
    expect(repository.local.isCancelled(), isTrue);

    await startCloud();
    expect(repository.local.isCancelled(), isTrue);
    expect(repository.cloud.isCancelled(), isFalse);

    repository.local.release();
    repository.cloud.release();
    await Future.wait(tasks);
    expect(controller.errorMessage, isNull);
    expect(controller.isScanningLocal, isFalse);
    expect(controller.isScanningCloud, isFalse);
  });

  test('starting local cannot reset an already cancelled cloud scan', () async {
    await startCloud();
    controller.cancelScan();
    expect(repository.cloud.isCancelled(), isTrue);

    await startLocal();
    expect(repository.cloud.isCancelled(), isTrue);
    expect(repository.local.isCancelled(), isFalse);
  });

  test(
    'cancelScan cancels every active source without an error state',
    () async {
      await startLocal();
      await startCloud();
      controller.cancelScan();
      expect(repository.local.isCancelled(), isTrue);
      expect(repository.cloud.isCancelled(), isTrue);

      repository.local.release();
      repository.cloud.release();
      await Future.wait(tasks);
      expect(controller.errorMessage, isNull);
      expect(controller.isScanningLocal, isFalse);
      expect(controller.isScanningCloud, isFalse);
    },
  );

  test(
    'local user cancellation keeps cached tracks and is not a failure',
    () async {
      const saved = MusicTrack(
        id: 'local:saved',
        sourceId: '/music',
        sourceType: MusicSourceType.local,
        title: 'Saved track',
      );
      controller.seedTracksForTesting([saved]);
      await startLocal();
      controller.cancelScan();
      repository.local.release();
      await Future.wait(tasks);

      expect(controller.errorMessage, isNull);
      expect(controller.scanStatus, isNull);
      expect(controller.rawTracks.single.id, saved.id);
    },
  );

  test('non-cancellation local scan errors are still reported', () async {
    repository.local.failure = const LocalLibraryScanException('Read failed');
    await startLocal();
    repository.local.release();
    await Future.wait(tasks);

    expect(controller.errorMessage, contains('Read failed'));
    expect(controller.isScanningLocal, isFalse);
  });

  test(
    'late local progress and success cannot replace a cancelled scan',
    () async {
      const saved = MusicTrack(
        id: 'local:saved',
        sourceId: '/music',
        sourceType: MusicSourceType.local,
        title: 'Saved track',
      );
      controller.seedTracksForTesting([saved]);
      await startLocal();
      controller.cancelScan();
      final status = controller.scanStatus;
      repository.local.progress?.call();
      expect(controller.scanStatus, status);
      repository.ignoreLocalCancellation = true;
      repository.local.release();
      await Future.wait(tasks);
      expect(controller.rawTracks.single.id, saved.id);
      expect(controller.errorMessage, isNull);
    },
  );
}

class _ConnectedAuthSession extends AuthSession {
  _ConnectedAuthSession({required super.client})
    : super(tokenStore: InMemoryTokenStore());

  @override
  bool get isConnected => true;
}

class _PendingScan {
  final started = Completer<void>();
  final finished = Completer<void>();
  bool Function() isCancelled = () => false;
  Exception? failure;
  void Function()? progress;

  void release() {
    if (!finished.isCompleted) finished.complete();
  }
}

class _ControlledRepository extends TuneberthLibraryRepository {
  _ControlledRepository({
    required super.database,
    required Open115Gateway gateway,
  }) : super(
         cloudGateway: gateway,
         localScanner: LocalLibraryScanner(
           metadataReader: LocalMetadataReader(),
         ),
       );

  final local = _PendingScan();
  final cloud = _PendingScan();
  bool ignoreLocalCancellation = false;

  @override
  Future<List<MusicTrack>> syncLocalFolders(
    List<String> folders, {
    void Function(int scannedFiles, int foundTracks)? onProgress,
    bool Function()? isCancelled,
  }) async {
    local.isCancelled = isCancelled ?? () => false;
    local.progress = () => onProgress?.call(999, 999);
    local.started.complete();
    await local.finished.future;
    if (local.failure != null) throw local.failure!;
    if (local.isCancelled() && !ignoreLocalCancellation) {
      throw const LocalLibraryScanException('Cancelled', isCancelled: true);
    }
    return [];
  }

  @override
  Future<List<MusicTrack>> syncCloudDirectory(
    String directoryId, {
    void Function(int scannedFolders, int foundTracks)? onProgress,
    bool Function()? isCancelled,
  }) async {
    cloud.isCancelled = isCancelled ?? () => false;
    cloud.started.complete();
    await cloud.finished.future;
    if (cloud.isCancelled()) {
      throw const Open115Exception(
        kind: Open115ErrorKind.cancelled,
        message: 'Cancelled',
      );
    }
    return [];
  }
}
