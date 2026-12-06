import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/offline/data/offline_download_manager.dart';
import 'package:tuneberth/features/offline/domain/offline_download.dart';
import 'package:tuneberth/features/offline/domain/offline_downloads.dart';
import 'package:tuneberth/features/playback/domain/playback_source.dart';

final _audio = List<int>.generate(32768, (index) => (index * 19) % 251);
final _digest = sha1.convert(_audio).toString();
final _track = MusicTrack(
  id: '115:maintenance',
  sourceId: 'maintenance',
  sourceType: MusicSourceType.cloud115,
  title: '维护期间保留下载意图',
  extension: 'flac',
  fileSize: _audio.length,
  sha1: _digest,
  modifiedAt: 123,
);

PlaybackSource _source(MusicTrack track) => PlaybackSource(
  trackId: track.id,
  uri: Uri.https('maintenance.invalid', '/audio'),
);

Future<void> _until(bool Function() condition) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) fail('Maintenance gate timed out');
    await Future<void>.delayed(const Duration(milliseconds: 2));
  }
}

/// Gates and fails the real flushed manifest write without replacing the
/// manager's scheduling, promotion, catalog or directory ownership logic.
final class _ManifestOverrides extends IOOverrides {
  Future<void> Function(String)? beforeWrite;

  @override
  File createFile(String path) {
    final file = super.createFile(path);
    return p.basename(path) == 'manifest.json.tmp'
        ? _ManifestFile(file, this)
        : file;
  }
}

final class _ManifestFile implements File {
  _ManifestFile(this.file, this.observer);
  final File file;
  final _ManifestOverrides observer;

  @override
  Future<File> writeAsString(
    String contents, {
    FileMode mode = FileMode.write,
    Encoding encoding = utf8,
    bool flush = false,
  }) async {
    await observer.beforeWrite?.call(contents);
    return file.writeAsString(
      contents,
      mode: mode,
      encoding: encoding,
      flush: flush,
    );
  }

  @override
  Future<File> rename(String path) => file.rename(path);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  final workspaceRoot = p.join(
    Directory.current.absolute.path,
    'tmp',
    'validation',
    'offline-maintenance-tests',
  );
  late Directory fixture;
  late Directory directory;
  late List<OfflineDownloadManager> managers;
  late List<Completer<void>> gates;
  late List<StreamController<List<int>>> bodies;
  late List<_ManifestOverrides> overrides;

  Completer<void> gate() {
    final result = Completer<void>();
    gates.add(result);
    return result;
  }

  OfflineDownloadManager manager({
    bool executionPermitted = true,
    Future<PlaybackSource> Function(MusicTrack, bool)? resolve,
    Future<http.StreamedResponse> Function(http.BaseRequest)? handle,
    Future<void> Function(List<MusicTrack>)? catalog,
  }) {
    final result = OfflineDownloadManager(
      directory: directory,
      accountId: () => 'maintenance-account',
      sessionEpoch: () => 0,
      authorizationGeneration: () => 31,
      executionPermitted: executionPermitted,
      resolveSource: resolve ?? (track, _) async => _source(track),
      clientFactory: () => MockClient.streaming((request, _) async {
        if (handle != null) return handle(request);
        return http.StreamedResponse(
          Stream.value(_audio),
          200,
          contentLength: _audio.length,
        );
      }),
      onCompletedTracksChanged: catalog,
      requireCatalogSync: true,
      networkTimeout: const Duration(seconds: 10),
    );
    managers.add(result);
    return result;
  }

  Future<void> remainsPending(Future<void> operation) async {
    var settled = false;
    unawaited(
      operation.then<void>(
        (_) => settled = true,
        onError: (Object _, StackTrace _) => settled = true,
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(settled, false);
  }

  Future<Map<String, dynamic>> savedRow() async {
    final payload = jsonDecode(
      await File(p.join(directory.path, 'manifest.json')).readAsString(),
    ) as Map<String, dynamic>;
    return Map<String, dynamic>.from(
      (payload['entries'] as List).single as Map,
    );
  }

  setUp(() async {
    await Directory(workspaceRoot).create(recursive: true);
    fixture = await Directory(workspaceRoot).createTemp('case-');
    directory = Directory(p.join(fixture.path, 'offline'));
    managers = [];
    gates = [];
    bodies = [];
    overrides = [];
  });

  tearDown(() async {
    for (final observer in overrides) {
      observer.beforeWrite = null;
    }
    for (final barrier in gates) {
      if (!barrier.isCompleted) barrier.complete();
    }
    try {
      for (final downloader in managers.reversed) {
        await downloader.close();
      }
      for (final body in bodies) {
        if (!body.isClosed) await body.close();
      }
    } finally {
      if (!p.isWithin(p.normalize(workspaceRoot), p.normalize(fixture.path))) {
        throw StateError('Maintenance test cleanup escaped its directory');
      }
      if (await fixture.exists()) await fixture.delete(recursive: true);
    }
  });

  test(
    'cold drain shares its future, revokes synchronously and never initializes',
    () async {
      var catalogCalls = 0;
      var requests = 0;
      final downloader = manager(
        catalog: (_) async {
          catalogCalls++;
        },
        handle: (_) async {
          requests++;
          return http.StreamedResponse(Stream.value(_audio), 200);
        },
      );
      expect(downloader.executionPermitted, true);
      Future<void>? reentered;
      downloader.addListener(() {
        reentered ??= downloader.drainForMaintenance();
      });
      final first = downloader.drainForMaintenance();
      expect(downloader.executionPermitted, false);
      expect(identical(first, downloader.drainForMaintenance()), true);
      expect(identical(first, reentered), true);
      await first;
      expect(await directory.exists(), false);
      expect(catalogCalls, 0);
      expect(requests, 0);
      expect(downloader.connectionState, OfflineConnectionState.initializing);
      await downloader.drainForMaintenance();
      expect(await directory.exists(), false);
    },
  );

  test(
    'existing initialization drains before final catalog confirmation',
    () async {
      final entered = gate();
      final release = gate();
      var catalogCalls = 0;
      final downloader = manager(
        catalog: (_) async {
          catalogCalls++;
          if (catalogCalls == 1) {
            entered.complete();
            await release.future;
          }
        },
      );
      final initializing = downloader.initialize();
      await entered.future;
      final draining = downloader.drainForMaintenance();
      await remainsPending(draining);
      release.complete();
      await Future.wait([initializing, draining]);
      expect(catalogCalls, 2);
      expect(downloader.executionPermitted, false);
    },
  );

  test(
    'revocation waits for the underlying source callback and preserves intent',
    () async {
      final entered = gate();
      final release = gate();
      var requests = 0;
      final downloader = manager(
        resolve: (track, _) async {
          entered.complete();
          await release.future;
          return _source(track);
        },
        handle: (_) async {
          requests++;
          return http.StreamedResponse(Stream.value(_audio), 200);
        },
      );
      await downloader.enqueue(_track);
      await entered.future;
      final original = downloader.entries.single;
      final draining = downloader.drainForMaintenance();
      expect(downloader.executionPermitted, false);
      expect(downloader.entries.single.intent, OfflineDownloadIntent.running);
      expect(downloader.entries.single.intentRevision, original.intentRevision);
      await remainsPending(draining);
      release.complete();
      await draining;
      final retained = downloader.entries.single;
      expect(retained.status, OfflineDownloadStatus.queued);
      expect(retained.systemInterrupted, true);
      expect(retained.intent, OfflineDownloadIntent.running);
      expect(retained.intentRevision, original.intentRevision);
      expect(retained.queueOrdinal, original.queueOrdinal);
      expect(requests, 0);
      final saved = await savedRow();
      expect(saved['intent'], 'running');
      expect(saved['intentRevision'], original.intentRevision);
      expect(saved['systemInterrupted'], true);
    },
  );

  test(
    'HTTP body cancellation and checkpoint finish before maintenance ACK',
    () async {
      final cancelling = gate();
      final releaseCancellation = gate();
      late StreamController<List<int>> body;
      body = StreamController<List<int>>(
        onListen: () => body.add(_audio.sublist(0, 4096)),
        onCancel: () async {
          if (!cancelling.isCompleted) cancelling.complete();
          await releaseCancellation.future;
        },
      );
      bodies.add(body);
      final downloader = manager(
        handle: (_) async => http.StreamedResponse(
          body.stream,
          200,
          contentLength: _audio.length,
        ),
      );
      await downloader.enqueue(_track);
      await _until(() => downloader.entries.single.receivedBytes == 4096);
      final original = downloader.entries.single;
      final draining = downloader.drainForMaintenance();
      await cancelling.future;
      await remainsPending(draining);
      releaseCancellation.complete();
      await draining;
      final retained = downloader.entries.single;
      expect(retained.intentRevision, original.intentRevision);
      expect(retained.intent, OfflineDownloadIntent.running);
      expect(retained.systemInterrupted, true);
      expect(retained.receivedBytes, 4096);
      expect(await File('${retained.filePath}.part').length(), 4096);
      expect(
        await File('${retained.filePath}.part.resume.json').exists(),
        true,
      );
      expect(await File(retained.filePath).exists(), false);
    },
  );

  test('catalog withdrawal appends tails and fixed point waits for the rollback publication', () async {
    final candidateEntered = gate();
    final releaseCandidate = gate();
    final rollbackEntered = gate();
    final releaseRollback = gate();
    var calls = 0;
    final downloader = manager(
      catalog: (_) async {
        calls++;
        if (calls == 2) {
          candidateEntered.complete();
          await releaseCandidate.future;
        } else if (calls == 3) {
          rollbackEntered.complete();
          await releaseRollback.future;
        }
      },
    );
    await downloader.enqueue(_track);
    await candidateEntered.future;
    final original = downloader.entries.single;
    final draining = downloader.drainForMaintenance();
    await remainsPending(draining);
    releaseCandidate.complete();
    await rollbackEntered.future;
    await remainsPending(draining);
    releaseRollback.complete();
    await draining;
    expect(calls, greaterThanOrEqualTo(4));
    expect(downloader.hasPendingCatalogPublication, false);
    expect(downloader.entries.single.intent, OfflineDownloadIntent.running);
    expect(downloader.entries.single.intentRevision, original.intentRevision);
    expect(downloader.entries.single.systemInterrupted, true);
    expect((await savedRow())['intent'], 'running');
  });

  test(
    'already accepted storage preference tail must finish before drain',
    () async {
      final entered = gate();
      final release = gate();
      final downloader = manager();
      await downloader.initialize();
      final quota = downloader.setStorageQuotaBytes(
        1024 * 1024,
        persist: (_) async {
          entered.complete();
          await release.future;
        },
      );
      await entered.future;
      final draining = downloader.drainForMaintenance();
      await remainsPending(draining);
      release.complete();
      await Future.wait([quota, draining]);
      expect(downloader.storageQuotaBytes, 1024 * 1024);
    },
  );

  test(
    'existing system suspension and maintenance never await themselves',
    () async {
      final entered = gate();
      final release = gate();
      final downloader = manager(
        resolve: (track, _) async {
          entered.complete();
          await release.future;
          return _source(track);
        },
      );
      await downloader.enqueue(_track);
      await entered.future;
      final original = downloader.entries.single;
      final suspension = downloader.suspendForSystem();
      final draining = downloader.drainForMaintenance();
      await remainsPending(draining);
      release.complete();
      await Future.wait([suspension, draining])
          .timeout(const Duration(seconds: 3));
      expect(downloader.executionPermitted, false);
      expect(downloader.entries.single.intentRevision, original.intentRevision);
      expect(downloader.entries.single.intent, OfflineDownloadIntent.running);
    },
  );

  test(
    'pending admission is interrupted after its actual manifest confirmation',
    () async {
      final observer = _ManifestOverrides();
      overrides.add(observer);
      final entered = gate();
      final release = gate();
      await IOOverrides.runWithIOOverrides(() async {
        final downloader = manager(executionPermitted: false);
        await downloader.initialize();
        var first = true;
        observer.beforeWrite = (payload) async {
          if (first && (jsonDecode(payload)['entries'] as List).isNotEmpty) {
            first = false;
            entered.complete();
            await release.future;
          }
        };
        final admission = downloader.enqueue(_track);
        await entered.future;
        final revision = downloader.entries.single.intentRevision;
        final draining = downloader.drainForMaintenance();
        await remainsPending(draining);
        release.complete();
        await Future.wait([admission, draining]);
        expect(downloader.entries.single.intentRevision, revision);
        expect(downloader.entries.single.systemInterrupted, true);
        expect((await savedRow())['intentRevision'], revision);
      }, observer);
    },
  );

  test(
    'final manifest failure propagates with execution still revoked',
    () async {
      final observer = _ManifestOverrides();
      overrides.add(observer);
      await IOOverrides.runWithIOOverrides(() async {
        final downloader = manager();
        await downloader.initialize();
        observer.beforeWrite = (_) async {
          throw const FileSystemException('Injected checkpoint failure');
        };
        final draining = downloader.drainForMaintenance();
        expect(identical(draining, downloader.drainForMaintenance()), true);
        await expectLater(draining, throwsA(isA<FileSystemException>()));
        expect(downloader.executionPermitted, false);
        await expectLater(
          downloader.drainForMaintenance(),
          throwsA(isA<FileSystemException>()),
        );
        observer.beforeWrite = null;
        await downloader.drainForMaintenance();
        expect(downloader.executionPermitted, false);
      }, observer);
    },
  );

  test(
    'final catalog failure propagates with directory ownership retained',
    () async {
      var failCatalog = false;
      final downloader = manager(
        catalog: (_) async {
          if (failCatalog) throw StateError('Injected catalog failure');
        },
      );
      await downloader.initialize();
      failCatalog = true;
      await expectLater(downloader.drainForMaintenance(), throwsStateError);
      expect(downloader.executionPermitted, false);
      expect(
        await File(p.join(directory.path, 'manifest.json')).exists(),
        true,
      );
      final competitor = manager();
      await expectLater(competitor.initialize(), throwsStateError);
      await expectLater(downloader.drainForMaintenance(), throwsStateError);
      failCatalog = false;
      await downloader.drainForMaintenance();
      expect(downloader.executionPermitted, false);
    },
  );

  test('a failed persistence tail appended by final catalog confirmation is not historical', () async {
    final observer = _ManifestOverrides();
    overrides.add(observer);
    var revokeDuringCatalog = false;
    var failAppendedWrite = false;
    late OfflineDownloadManager downloader;
    await IOOverrides.runWithIOOverrides(() async {
      downloader = manager(
        executionPermitted: false,
        catalog: (_) async {
          if (revokeDuringCatalog) {
            // Account revocation remains legal while the Owner maintenance
            // gate is held and appends its own durable cancellation write.
            revokeDuringCatalog = false;
            failAppendedWrite = true;
            downloader.cancelForSessionChange();
          }
        },
      );
      await downloader.enqueue(_track);
      observer.beforeWrite = (_) async {
        if (failAppendedWrite) {
          throw const FileSystemException('Injected late revocation failure');
        }
      };
      revokeDuringCatalog = true;
      await expectLater(
        downloader.drainForMaintenance(),
        throwsA(isA<FileSystemException>()),
      );
      expect(downloader.entries.single.intent, OfflineDownloadIntent.cancelled);
      expect(downloader.executionPermitted, false);
      failAppendedWrite = false;
      await downloader.drainForMaintenance();
      expect((await savedRow())['intent'], 'cancelled');
    }, observer);
  });

  test(
    'failed initialization is not mistaken for an uninitialized cold store',
    () async {
      var failStartup = true;
      var catalogCalls = 0;
      final downloader = manager(
        catalog: (_) async {
          catalogCalls++;
          if (failStartup) {
            throw StateError('Injected startup publication failure');
          }
        },
      );
      await expectLater(downloader.initialize(), throwsStateError);
      failStartup = false;
      await expectLater(downloader.drainForMaintenance(), throwsStateError);
      await expectLater(downloader.drainForMaintenance(), throwsStateError);
      expect(catalogCalls, 1);
      expect(downloader.executionPermitted, false);
      expect(downloader.connectionState, OfflineConnectionState.unavailable);
    },
  );
}
