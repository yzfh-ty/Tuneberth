import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tuneberth/app/app_dependencies.dart';
import 'package:tuneberth/core/backup/backup_restore_identity.dart';
import 'package:tuneberth/core/owner/owner_client.dart';
import 'package:tuneberth/core/owner/owner_downloads.dart';
import 'package:tuneberth/core/owner/owner_wire.dart';
import 'package:tuneberth/core/storage/app_preferences.dart';
import 'package:tuneberth/core/storage/music_database.dart';
import 'package:tuneberth/features/library/data/offline_media_content_verifier.dart';
import 'package:tuneberth/features/library/domain/media_content_verification.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/library/domain/track_metadata_override.dart';
import 'package:tuneberth/features/offline/data/offline_download_manager.dart';
import 'package:tuneberth/features/offline/data/offline_media_store.dart';
import 'package:tuneberth/features/offline/data/offline_owner_downloads.dart';
import 'package:tuneberth/features/offline/data/offline_owner_endpoint.dart';
import 'package:tuneberth/features/offline/domain/offline_content_verification.dart';
import 'package:tuneberth/features/offline/domain/offline_download.dart';
import 'package:tuneberth/features/offline/domain/offline_downloads.dart';
import 'package:tuneberth/features/offline/domain/offline_owner_protocol.dart';
import 'package:tuneberth/features/playback/domain/playback_session_snapshot.dart';
import 'package:tuneberth/features/playback/domain/playback_source.dart';

final _body = List<int>.generate(8192, (i) => i % 251);
final _cloud = MusicTrack(
  id: '115:offline-content',
  sourceId: 'offline-content',
  sourceType: MusicSourceType.cloud115,
  title: 'Downloaded audio',
  extension: 'flac',
  fileName: 'fixture.flac',
  fileSize: _body.length,
  sha1: sha1.convert(_body).toString(),
  modifiedAt: 1,
);
final _expected = MediaContentFingerprint.fromTrack(_cloud);

TypeMatcher<MediaContentVerificationException> _failure(
  MediaContentVerificationFailure value,
) => isA<MediaContentVerificationException>().having(
  (e) => e.failure,
  'failure',
  value,
);

class _Fixture {
  late Directory directory;
  late OfflineDownloadManager manager;
  String? account = 'owner-account';
  int networkRequests = 0;
  MusicDatabase? database;
  bool graphOwnsDatabase = false;

  Future<void> initialize({
    bool withDatabase = false,
    OfflineMediaStoreRouter? stores,
  }) async {
    directory = await Directory.systemTemp.createTemp('offline-fresh-content-');
    if (withDatabase) database = await MusicDatabase.openInMemory();
    manager = OfflineDownloadManager(
      directory: directory,
      mediaStores: stores,
      accountId: () => account,
      sessionEpoch: () => 0,
      authorizationGeneration: () => account == null ? null : 11,
      resolveSource: (track, force) async => PlaybackSource(
        trackId: track.id,
        uri: Uri.parse('https://unit.invalid/audio'),
      ),
      clientFactory: () => MockClient((request) async {
        networkRequests++;
        return http.Response.bytes(
          _body,
          200,
          headers: {'content-length': '${_body.length}'},
        );
      }),
      requireCatalogSync: withDatabase,
      onCompletedTracksChanged: withDatabase
          ? (tracks) =>
                database!.syncTracksForSource(MusicSourceType.offline, tracks)
          : null,
    );
    await manager.enqueue(_cloud);
    await manager.waitForIdle();
    expect(manager.entries.single.status, OfflineDownloadStatus.completed);
    account = null;
  }

  MusicTrack get target => manager.entries.single.localTrack;
  File get file => File(manager.entries.single.filePath);
  Future<void> close() async {
    await manager.close();
    if (!graphOwnsDatabase) await database?.close();
    await directory.delete(recursive: true);
  }
}

/// The operating system still supplies file identity and actual bytes. Only
/// asynchronous reads/close acknowledgements are controlled by these hooks.
final class _ReadIO extends IOOverrides {
  _ReadIO(this.selected);
  final String selected;
  int opens = 0;
  int closeCalls = 0;
  int failingCloses = 0;
  bool closed = false;
  Completer<void>? readGate;
  final enteredRead = Completer<void>();
  @override
  File createFile(String path) {
    final real = super.createFile(path);
    return path == selected ? _File(real, this) : real;
  }
}

class _File implements File {
  _File(this.real, this.io);
  final File real;
  final _ReadIO io;
  @override
  String get path => real.path;
  @override
  Uri get uri => real.uri;
  @override
  Future<FileStat> stat() => real.stat();
  @override
  Future<String> resolveSymbolicLinks() => real.resolveSymbolicLinks();
  @override
  Future<int> length() => real.length();
  @override
  Future<RandomAccessFile> open({FileMode mode = FileMode.read}) async {
    io.opens++;
    return _Reader(await real.open(mode: mode), io);
  }

  @override
  Future<FileSystemEntity> delete({bool recursive = false}) async {
    if (!io.closed) {
      throw StateError('Deletion preceded actual verifier reader close');
    }
    return real.delete(recursive: recursive);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Reader implements RandomAccessFile {
  _Reader(this.real, this.io);
  final RandomAccessFile real;
  final _ReadIO io;
  @override
  Future<int> readInto(List<int> buffer, [int start = 0, int? end]) async {
    if (!io.enteredRead.isCompleted) io.enteredRead.complete();
    await io.readGate?.future;
    return real.readInto(buffer, start, end);
  }

  @override
  Future<void> close() async {
    io.closeCalls++;
    if (io.failingCloses > 0) {
      io.failingCloses--;
      throw StateError('Real reader close acknowledgement failed');
    }
    await real.close();
    io.closed = true;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Transport implements OwnerTransport {
  _Transport(this.server, this.directory);
  final OwnerWireServer server;
  final Directory directory;
  final eventsController = StreamController<String>.broadcast();
  final disconnectsController = StreamController<void>.broadcast();
  @override
  Stream<String> get events => eventsController.stream;
  @override
  Stream<void> get disconnects => disconnectsController.stream;
  @override
  Future<OwnerHandshake> attach() async => OwnerHandshake(
    bootId: 'offline-content-owner',
    connectionId: 'offline-content-ui',
    filesPath: directory.path,
    cachePath: directory.path,
  );
  @override
  Future<String> exchange(String frame) =>
      server.exchange('offline-content-ui', frame);
  @override
  Future<void> detach() => server.detach('offline-content-ui');
}

class _ManagedStore
    implements OfflineMediaStore, OfflineMediaStoreContentScope {
  @override
  final descriptor = OfflineMediaStoreDescriptor(
    kind: OfflineMediaStoreKind.androidSaf,
    storeId: 'a' * 32,
    storageGeneration: 1,
    nativeStore: OfflineNativeStore(
      treeUri: 'content://provider/tree/root',
      rootUri: 'content://provider/tree/root/document/store',
      markerUri: 'content://provider/tree/root/document/marker',
      storeId: 'a' * 32,
      grantPersistedAtMillis: 1,
    ),
  );
  final bodies = <String, List<int>>{};
  int grant = 1;
  bool changeGrantDuringRead = false;
  @override
  Map<String, String> get contentVerificationScope => {
    'treeUri': descriptor.nativeStore!.treeUri,
    'rootUri': descriptor.nativeStore!.rootUri,
    'markerUri': descriptor.nativeStore!.markerUri,
    'grantPersistedAtMillis': '$grant',
  };
  @override
  Future<OfflineMediaStoreHealth> health() async =>
      const OfflineMediaStoreHealth(available: true);
  @override
  Future<OfflineNativeDocument> createDocument({
    required String creationId,
    required String extension,
    required int expectedBytes,
    required String expectedSha1,
  }) async {
    final doc = OfflineNativeDocument(
      documentUri: 'content://provider/tree/root/document/$creationId',
      documentId: creationId,
      creationId: creationId,
      storeId: descriptor.storeId,
      ownershipProof: 'owned-document-proof',
    );
    bodies[doc.documentUri] = [];
    return doc;
  }

  @override
  Future<void> copyVerifiedBody(
    File body,
    OfflineNativeDocument doc, {
    required int expectedBytes,
    required String expectedSha1,
    void Function()? checkCurrent,
  }) async {
    checkCurrent?.call();
    bodies[doc.documentUri] = await body.readAsBytes();
  }

  @override
  Future<OfflineMediaReference> verifyDocument(
    OfflineNativeDocument doc, {
    required int expectedBytes,
    required String expectedSha1,
    void Function()? checkCurrent,
  }) async {
    checkCurrent?.call();
    final bytes = bodies[doc.documentUri]!;
    if (bytes.length != expectedBytes ||
        sha1.convert(bytes).toString() != expectedSha1) {
      throw const OfflineMediaStoreException(
        OfflineMediaFailure.invalidContent,
      );
    }
    return OfflineMediaReference(
      descriptor: descriptor,
      document: doc,
      byteSize: expectedBytes,
      sha1: expectedSha1,
    );
  }

  @override
  Future<bool> verifyReference(
    OfflineMediaReference ref, {
    void Function()? checkCurrent,
  }) async {
    checkCurrent?.call();
    final body = bodies[ref.document.documentUri]!;
    final valid =
        body.length == ref.byteSize &&
        sha1.convert(body).toString() == ref.sha1;
    if (changeGrantDuringRead) grant++;
    checkCurrent?.call();
    return valid;
  }

  @override
  Future<void> removeDocument(OfflineNativeDocument doc) async =>
      bodies.remove(doc.documentUri);
  @override
  Future<void> close() async {}
  @override
  Future<void> exportVerifiedBody(
    OfflineMediaReference ref,
    File target, {
    void Function()? checkCurrent,
  }) => throw UnsupportedError('Not used');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _Fixture fixture;
  setUp(() => fixture = _Fixture());
  tearDown(() => fixture.close());

  test('completed private copy obtains full fresh proof without account or network', () async {
    await fixture.initialize();
    final observation = await fixture.manager.verifyOfflineContent(
      fixture.target,
      expected: _expected,
    );
    expect(observation.trackId, fixture.target.id);
    expect(observation.fingerprint, _expected);
    expect(observation.sourceScope['kind'], 'offline-private');
    expect(observation.sourceScope['uri'], fixture.file.uri.toString());
    expect(fixture.networkRequests, 1);
  });

  test('same-size modified body is rejected and does not mutate completed catalog authority', () async {
    await fixture.initialize();
    final target = fixture.target;
    final before = await fixture.file.stat();
    await fixture.file.writeAsBytes([..._body]..[4097] ^= 0xff);
    await fixture.file.setLastModified(before.modified);
    await expectLater(
      fixture.manager.verifyOfflineContent(target, expected: _expected),
      throwsA(_failure(MediaContentVerificationFailure.contentMismatch)),
    );
    expect(fixture.manager.entries.single.isComplete, isTrue);
    expect(fixture.networkRequests, 1);
  });

  test('a valid retained body of a paused task is not an independent completed source', () async {
    await fixture.initialize();
    final target = fixture.target;
    await fixture.manager.close();
    final manifest = File(p.join(fixture.directory.path, 'manifest.json'));
    final raw =
        jsonDecode(await manifest.readAsString()) as Map<String, dynamic>;
    final entry = (raw['entries'] as List).single as Map<String, dynamic>;
    entry['status'] = 'paused';
    entry['intent'] = 'paused';
    await manifest.writeAsString(jsonEncode(raw), flush: true);
    fixture.manager = OfflineDownloadManager(
      directory: fixture.directory,
      accountId: () => null,
      sessionEpoch: () => 0,
      authorizationGeneration: () => null,
      executionPermitted: false,
      resolveSource: (_, _) async => throw StateError('No network authority'),
    );
    await fixture.manager.initialize();
    expect(fixture.manager.entries.single.isPaused, isTrue);
    expect(fixture.manager.canVerifyOfflineTarget(target), isFalse);
    await expectLater(
      fixture.manager.verifyOfflineContent(target, expected: _expected),
      throwsA(_failure(MediaContentVerificationFailure.invalidTarget)),
    );
    expect(await fixture.file.exists(), isTrue);
  });

  test('managed SAF proof reads the body and binds the effective grant around verification', () async {
    final store = _ManagedStore();
    await fixture.initialize(
      stores: OfflineMediaStoreRouter(
        initialDescriptor: store.descriptor,
        createStore: (_) async => store,
      ),
    );
    final target = fixture.target;
    final first = await fixture.manager.verifyOfflineContent(
      target,
      expected: _expected,
    );
    expect(first.sourceScope['kind'], 'offline-saf');
    expect(first.sourceScope['uri'], target.filePath);
    store.changeGrantDuringRead = true;
    await expectLater(
      fixture.manager.verifyOfflineContent(target, expected: _expected),
      throwsA(_failure(MediaContentVerificationFailure.sourceChanged)),
    );
    store.changeGrantDuringRead = false;
    final uri =
        fixture.manager.entries.single.mediaReference!.document.documentUri;
    store.bodies[uri] = [..._body]..[4097] ^= 0xff;
    await expectLater(
      fixture.manager.verifyOfflineContent(target, expected: _expected),
      throwsA(_failure(MediaContentVerificationFailure.contentMismatch)),
    );
    expect(fixture.manager.entries.single.isComplete, isTrue);
  });

  test(
    'proof wire cannot pair a private kind with an external content locator',
    () async {
      await fixture.initialize();
      final observed = await fixture.manager.verifyOfflineContent(
        fixture.target,
        expected: _expected,
      );
      final raw = observed.toJson();
      raw['sourceScope'] = {
        ...observed.sourceScope,
        'uri': 'content://provider/document/other',
      };
      expect(
        () => OfflineContentObservation.fromJson(raw),
        throwsA(_failure(MediaContentVerificationFailure.invalidTarget)),
      );
    },
  );

  test('a removed entry and a forged offline locator cannot become a verified target', () async {
    await fixture.initialize();
    final target = fixture.target;
    await expectLater(
      fixture.manager.verifyOfflineContent(
        target.copyWith(filePath: p.join(fixture.directory.path, 'other.flac')),
        expected: _expected,
      ),
      throwsA(_failure(MediaContentVerificationFailure.invalidTarget)),
    );
    await fixture.manager.remove(fixture.manager.entries.single.id);
    expect(fixture.manager.canVerifyOfflineTarget(target), isFalse);
    await expectLater(
      fixture.manager.verifyOfflineContent(target, expected: _expected),
      throwsA(_failure(MediaContentVerificationFailure.invalidTarget)),
    );
  });

  test(
    'fresh proof recheck detects changed scope even for identical bytes',
    () async {
      await fixture.initialize();
      final verifier = OfflineMediaContentVerifier(
        source: () => fixture.manager,
      );
      addTearDown(verifier.close);
      final proof = await verifier.verifyTarget(
        fixture.target,
        expected: _expected,
      );
      final before = await fixture.file.lastModified();
      await fixture.file.setLastModified(
        before.add(const Duration(seconds: 1)),
      );
      await expectLater(
        proof.ensureCurrent(),
        throwsA(_failure(MediaContentVerificationFailure.sourceChanged)),
      );
    },
  );

  test('failed real close is retained and confirmed before removal touches the body', () async {
    await fixture.initialize();
    final target = fixture.target;
    final io = _ReadIO(fixture.file.path)..failingCloses = 2;
    await IOOverrides.runWithIOOverrides(() async {
      await expectLater(
        fixture.manager.verifyOfflineContent(target, expected: _expected),
        throwsA(_failure(MediaContentVerificationFailure.unavailable)),
      );
      expect(io.closed, isFalse);
      expect(io.opens, 1);
      await fixture.manager.remove(fixture.manager.entries.single.id);
      expect(io.closed, isTrue);
      expect(io.closeCalls, 3);
    }, io);
  });

  test(
    'close cancels and drains the original read before releasing the manager',
    () async {
      await fixture.initialize();
      final target = fixture.target;
      final io = _ReadIO(fixture.file.path)..readGate = Completer<void>();
      await IOOverrides.runWithIOOverrides(() async {
        final reading = fixture.manager.verifyOfflineContent(
          target,
          expected: _expected,
        );
        final rejected = expectLater(
          reading,
          throwsA(_failure(MediaContentVerificationFailure.cancelled)),
        );
        await io.enteredRead.future;
        var closed = false;
        final closing = fixture.manager.close().then((_) => closed = true);
        await Future<void>.delayed(Duration.zero);
        expect(closed, isFalse);
        io.readGate!.complete();
        await rejected;
        await closing;
        expect(io.closed, isTrue);
      }, io);
    },
  );

  test('Owner read-only fresh proof works under unknown account and stays out of mutation ledger', () async {
    await fixture.initialize();
    final endpoint = OfflineOwnerEndpoint(
      downloads: fixture.manager,
      identity: () => const OfflineOwnerIdentity(
        bootId: 'offline-content-owner',
        authorizationGeneration: 0,
        accountId: null,
        accountScopeKnown: false,
      ),
    );
    final handler = OwnerDownloadsHandler(endpoint: endpoint, emit: (_, _) {});
    final operations = <String>[];
    var wrongLocator = false;
    final server = OwnerWireServer(
      bootId: 'offline-content-owner',
      dispatch: (operation, payload, context) async {
        operations.add(operation);
        final result = await handler.handle(operation, payload, context);
        if (wrongLocator && operation == 'downloads.verifyMedia') {
          final raw = Map<String, Object?>.from(result['observation'] as Map);
          raw['sourceScope'] = {
            ...raw['sourceScope'] as Map,
            'uri': File(p.join(fixture.directory.path, 'wrong.flac')).uri
                .toString(),
          };
          return {'observation': raw};
        }
        return result;
      },
      sendEvent: (_, _) {},
    );
    final transport = _Transport(server, fixture.directory);
    final rpc = OwnerClient(transport: transport);
    final facade = OfflineOwnerDownloads(NativeOfflineOwnerConnection(rpc));
    addTearDown(() async {
      await facade.detach();
      facade.dispose();
      await rpc.close();
      await handler.close();
      await endpoint.close();
      await server.close();
      await transport.eventsController.close();
      await transport.disconnectsController.close();
    });
    await rpc.initialize();
    await facade.refresh();
    final verifier = OfflineMediaContentVerifier(source: () => facade);
    addTearDown(verifier.close);
    final proof = await verifier.verifyTarget(
      fixture.target,
      expected: _expected,
    );
    await proof.ensureCurrent();
    expect(proof.sourceScope['ownerBootId'], 'offline-content-owner');
    expect(
      operations.where((op) => op == 'downloads.verifyMedia'),
      hasLength(2),
    );
    expect(operations, isNot(contains('downloads.execute')));
    expect(fixture.networkRequests, 1);
    expect(facade.connectionState, OfflineConnectionState.ready);
    final confirmed = facade.entries;
    wrongLocator = true;
    await expectLater(
      verifier.verifyTarget(fixture.target, expected: _expected),
      throwsA(_failure(MediaContentVerificationFailure.sourceChanged)),
    );
    expect(identical(facade.entries, confirmed), isTrue);
    expect(facade.connectionState, OfflineConnectionState.ready);
    wrongLocator = false;
    final io = _ReadIO(fixture.file.path)..readGate = Completer<void>();
    await IOOverrides.runWithIOOverrides(() async {
      final reading = facade.verifyOfflineContent(
        fixture.target,
        expected: _expected,
      );
      final rejected = expectLater(
        reading,
        throwsA(_failure(MediaContentVerificationFailure.cancelled)),
      );
      await io.enteredRead.future;
      var detached = false;
      final detaching = facade.detach().then((_) => detached = true);
      await Future<void>.delayed(Duration.zero);
      expect(detached, isFalse);
      io.readGate!.complete();
      await rejected;
      await detaching;
      expect(io.closed, isTrue);
    }, io);
  });

  test('Owner SAF source resolution and cloud shortcut bind to the matching managed reference', () async {
    final store = _ManagedStore();
    await fixture.initialize(
      stores: OfflineMediaStoreRouter(
        initialDescriptor: store.descriptor,
        createStore: (_) async => store,
      ),
    );
    fixture.account = 'owner-account';
    final endpoint = OfflineOwnerEndpoint(
      downloads: fixture.manager,
      identity: () => const OfflineOwnerIdentity(
        bootId: 'offline-content-owner',
        authorizationGeneration: 11,
        accountId: 'owner-account',
      ),
    );
    final handler = OwnerDownloadsHandler(endpoint: endpoint, emit: (_, _) {});
    var wrongSource = false;
    final server = OwnerWireServer(
      bootId: 'offline-content-owner',
      dispatch: (operation, payload, context) async {
        final result = await handler.handle(operation, payload, context);
        if (wrongSource &&
            operation == 'downloads.execute' &&
            result['value'] != null) {
          result['value'] = {
            ...result['value'] as Map,
            'uri': 'content://provider/document/not-the-owned-copy',
          };
        }
        return result;
      },
      sendEvent: (_, _) {},
    );
    final transport = _Transport(server, fixture.directory);
    final rpc = OwnerClient(transport: transport);
    final facade = OfflineOwnerDownloads(NativeOfflineOwnerConnection(rpc));
    addTearDown(() async {
      await facade.detach();
      facade.dispose();
      await rpc.close();
      await handler.close();
      await endpoint.close();
      await server.close();
      await transport.eventsController.close();
      await transport.disconnectsController.close();
    });
    await rpc.initialize();
    await facade.refresh();
    final reference = facade.entries.single.mediaReference!;
    expect(
      (await facade.resolveLocalSource(fixture.target))!.uri,
      reference.uri,
    );
    expect((await facade.resolveLocalSource(_cloud))!.uri, reference.uri);
    expect(fixture.networkRequests, 1);
    wrongSource = true;
    await expectLater(
      facade.resolveLocalSource(fixture.target),
      throwsA(isA<OfflineOwnerProtocolException>()),
    );
    expect(facade.entries.single.mediaReference!.toJson(), reference.toJson());
  });

  test('private Owner source cannot gain a content URI without a managed reference', () async {
    await fixture.initialize();
    final endpoint = OfflineOwnerEndpoint(
      downloads: fixture.manager,
      identity: () => const OfflineOwnerIdentity(
        bootId: 'offline-content-owner',
        authorizationGeneration: 0,
        accountId: null,
        accountScopeKnown: false,
      ),
    );
    final handler = OwnerDownloadsHandler(endpoint: endpoint, emit: (_, _) {});
    final server = OwnerWireServer(
      bootId: 'offline-content-owner',
      dispatch: (operation, payload, context) async {
        final result = await handler.handle(operation, payload, context);
        if (operation == 'downloads.execute' && result['value'] != null) {
          result['value'] = {
            ...result['value'] as Map,
            'uri': 'content://provider/document/unowned',
          };
        }
        return result;
      },
      sendEvent: (_, _) {},
    );
    final transport = _Transport(server, fixture.directory);
    final rpc = OwnerClient(transport: transport);
    final facade = OfflineOwnerDownloads(NativeOfflineOwnerConnection(rpc));
    addTearDown(() async {
      await facade.detach();
      facade.dispose();
      await rpc.close();
      await handler.close();
      await endpoint.close();
      await server.close();
      await transport.eventsController.close();
      await transport.disconnectsController.close();
    });
    await rpc.initialize();
    await facade.refresh();
    await expectLater(
      facade.resolveLocalSource(fixture.target),
      throwsA(isA<OfflineOwnerProtocolException>()),
    );
    expect(facade.entries.single.mediaReference, isNull);
  });

  test('graph relink into completed copy preserves labels, collections, history and session occurrences', () async {
    SharedPreferences.setMockInitialValues({});
    await fixture.initialize(withDatabase: true);
    final database = fixture.database!;
    final target = fixture.target;
    const origin = RestoredTrackOrigin(
      libraryId: '11111111111111111111111111111111',
      trackId: 'offline:old-copy',
      sourceType: MusicSourceType.offline,
    );
    final missing = MusicTrack(
      id: backupRestoredTrackId(origin.libraryId, origin.trackId),
      sourceId: '',
      sourceType: MusicSourceType.unresolved,
      title: 'Restored copy',
      sha1: target.sha1,
      fileSize: target.fileSize,
      restoredFrom: origin,
    );
    await database.upsertTracks([missing]);
    await database.setFavorite(missing.id, true);
    await database.setFavorite(target.id, true);
    final playlist = await database.createPlaylist('Recovered playlist');
    await database.addTrackToPlaylist(playlist, missing.id);
    await database.addTrackToPlaylist(playlist, target.id);
    await database.recordPlayback(
      target.id,
      positionMs: 100,
      incrementPlayCount: true,
    );
    await Future<void>.delayed(const Duration(milliseconds: 3));
    await database.recordPlayback(
      missing.id,
      positionMs: 2500,
      incrementPlayCount: true,
    );
    await database.saveMetadataOverride(
      target,
      null,
      TrackMetadataOverride(
        sha1: target.sha1,
        byteSize: target.fileSize,
        title: 'My offline title',
      ),
    );
    final preferences = await AppPreferences.load();
    final graph = AppDependencies.createInMemory(
      preferences: preferences,
      database: database,
      offlineDownloads: fixture.manager,
    );
    fixture.graphOwnsDatabase = true;
    addTearDown(graph.dispose);
    await graph.libraryController.initialize();
    await preferences.setPlaybackSession(
      PlaybackSessionSnapshot(
        queueIds: [missing.id, target.id, missing.id],
        currentIndex: 0,
        position: const Duration(seconds: 2),
      ),
    );
    await preferences.setLyricOffset(
      missing.id,
      const Duration(milliseconds: 400),
    );
    expect(
      graph.libraryController
          .matchingMediaRelinkCandidates(missing)
          .map((e) => e.id),
      [target.id],
    );
    final preview = await graph.libraryController.prepareMediaRelink(
      missing,
      target,
    );
    await graph.libraryController.commitMediaRelink(preview);
    final catalog = await database.getCatalogSnapshot();
    expect(catalog.tracks.map((e) => e.id), [target.id]);
    expect(catalog.favoriteIds, {target.id});
    expect(catalog.playlists.single.trackIds, [target.id]);
    expect(catalog.metadataOverrides[target.id]!.title, 'My offline title');
    final history = (await database.getBackupSnapshot()).history.single;
    expect(history.playCount, 2);
    expect(history.lastPositionMs, 2500);
    expect(preferences.playbackSession!.queueIds, [
      target.id,
      target.id,
      target.id,
    ]);
    expect(preferences.playbackSession!.position, const Duration(seconds: 2));
    expect(
      preferences.lyricOffsetFor(target.id),
      const Duration(milliseconds: 400),
    );
    expect(
      fixture.manager.entries.single.id,
      target.id.substring('offline:'.length),
    );
    expect(fixture.networkRequests, 1);
  });
}
