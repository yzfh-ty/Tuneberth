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
import 'package:tuneberth/features/playback/domain/playback_source.dart';

final _audio = List<int>.generate(4096, (index) => (index * 23) % 251);
final _digest = sha1.convert(_audio).toString();

MusicTrack _track(String name) => MusicTrack(
  id: '115:$name',
  sourceId: name,
  sourceType: MusicSourceType.cloud115,
  title: name,
  extension: 'flac',
  fileSize: _audio.length,
  sha1: _digest,
  modifiedAt: 789,
);

void main() {
  final workspaceRoot = p.normalize(
    p.join(
      Directory.current.absolute.path,
      'tmp',
      'validation',
      'admission-outbox-race-tests',
    ),
  );
  late Directory directory;
  late List<OfflineDownloadManager> managers;
  late List<Completer<void>> gates;
  late List<String> resolutions;
  late List<String> requests;

  Completer<void> gate() {
    final barrier = Completer<void>();
    gates.add(barrier);
    return barrier;
  }

  OfflineDownloadManager manager(Directory target) {
    final downloader = OfflineDownloadManager(
      directory: target,
      accountId: () => 'race-account',
      sessionEpoch: () => 0,
      authorizationGeneration: () => 31,
      executionPermitted: false,
      resolveSource: (track, _) async {
        resolutions.add(track.id);
        return PlaybackSource(
          trackId: track.id,
          uri: Uri.https('race.invalid', '/${track.sourceId}'),
        );
      },
      clientFactory: () => MockClient.streaming((request, _) async {
        requests.add(request.url.path);
        return http.StreamedResponse(
          Stream.value(_audio),
          200,
          contentLength: _audio.length,
        );
      }),
    );
    managers.add(downloader);
    return downloader;
  }

  Future<Map<String, dynamic>> manifest(Directory target) async => jsonDecode(
    await File(p.join(target.path, 'manifest.json')).readAsString(),
  ) as Map<String, dynamic>;

  Future<void> proveColdRecoveryRejects(List<MusicTrack> rejected) async {
    // Copy the actual committed bytes before closing the original manager.
    // Its later cleanup write must not repair the state being tested here.
    final coldDirectory = Directory(p.join(directory.path, 'cold'));
    await coldDirectory.create();
    await File(p.join(directory.path, 'manifest.json'))
        .copy(p.join(coldDirectory.path, 'manifest.json'));
    final cold = manager(coldDirectory);
    await cold.initialize();
    final pending = await cold.readPendingSchedule();
    final rejectedIds = rejected.map((track) => track.id).toSet();
    final rejectedEntryIds = {
      for (final track in rejected)
        if (cold.entryFor(track) case final entry?) entry.id,
    };
    expect(
      pending?.targets.any(
            (target) => rejectedEntryIds.contains(target.entryId),
          ) ??
          false,
      isFalse,
    );
    await cold.resumeAfterSystem(
      accountId: 'race-account',
      sessionEpoch: 0,
      authorizationGeneration: 31,
    );
    await cold.waitForIdle();
    expect(resolutions.where(rejectedIds.contains), isEmpty);
    expect(
      requests.where(
        (path) => rejected.any((track) => path == '/${track.sourceId}'),
      ),
      isEmpty,
    );
  }

  setUp(() async {
    await Directory(workspaceRoot).create(recursive: true);
    directory = await Directory(workspaceRoot).createTemp('case-');
    managers = [];
    gates = [];
    resolutions = [];
    requests = [];
  });

  tearDown(() async {
    for (final barrier in gates) {
      if (!barrier.isCompleted) barrier.complete();
    }
    try {
      for (final downloader in managers.reversed) {
        await downloader.close();
      }
    } finally {
      final target = p.normalize(directory.absolute.path);
      if (!p.isWithin(workspaceRoot, target)) {
        throw StateError('Test cleanup escaped its workspace directory');
      }
      if (await directory.exists()) await directory.delete(recursive: true);
    }
  });

  for (final scenario in const [
    (batch: false, suspend: false),
    (batch: false, suspend: true),
    (batch: true, suspend: true),
  ]) {
    test(
      '${scenario.batch ? 'batch' : 'single'} rejected admission cannot leak '
      'through concurrent ACK${scenario.suspend ? ' and system suspension' : ''}',
      () async {
        final downloader = manager(directory);
        await downloader.initialize();
        final initial = (await downloader.readPendingSchedule())!;
        await downloader.acknowledgeSchedule(initial.revision);
        await downloader.enqueue(_track('already-committed'));
        final scheduled = (await downloader.readPendingSchedule())!;
        final rejected = [
          _track('rejected-first'),
          if (scenario.batch) _track('rejected-second'),
        ];
        final ackEntered = gate();
        final releaseAck = gate();
        final payloads = <Map<String, dynamic>>[];
        final io = _ManifestIO()
          ..beforeWrite = (contents) async {
            payloads.add(jsonDecode(contents) as Map<String, dynamic>);
            if (payloads.length == 1) {
              ackEntered.complete();
              await releaseAck.future;
            } else if (payloads.length == 2) {
              throw const FileSystemException(
                'Injected admission manifest failure',
              );
            }
          };

        await IOOverrides.runZoned(() async {
          final firstAck = downloader.acknowledgeSchedule(scheduled.revision);
          await ackEntered.future;
          final Future<Object?> admission = scenario.batch
              ? downloader.enqueueBatch(rejected)
              : downloader.enqueue(rejected.single).then<Object?>((_) => null);
          // Attach error handling before releasing any failing I/O operation.
          final admissionOutcome = admission.then<Object?>(
            (value) => value,
            onError: (Object error) => error,
          );
          await _until(
            () => rejected.every(
              (track) => downloader.entryFor(track)?.isActive == true,
            ),
          );
          final staged = [
            for (final track in rejected) downloader.entryFor(track)!,
          ];
          Future<void>? suspension;
          if (scenario.suspend) {
            suspension = downloader.suspendForSystem();
            for (final entry in staged) {
              final interrupted = downloader.entryFor(entry.track)!;
              expect(identical(interrupted, entry), isFalse);
              expect(interrupted.intentRevision, entry.intentRevision);
              expect(interrupted.systemInterrupted, isTrue);
            }
          }

          // This ACK enters while the candidate is visible in memory and its
          // own admission write is queued. Capturing entries outside the real
          // persistence gate would save this unconfirmed running candidate
          // after the admission's preceding write has failed.
          final laterAck = downloader.acknowledgeSchedule(scheduled.revision);
          expect(resolutions, isEmpty);
          releaseAck.complete();
          await firstAck;
          final outcome = await admissionOutcome;
          if (scenario.batch) {
            expect(outcome, isA<OfflineEnqueueBatchResult>());
            final result = outcome! as OfflineEnqueueBatchResult;
            expect(result.accepted, 0);
            expect(result.failed, rejected.length);
            expect(result.skipped, 0);
          } else {
            expect(outcome, isA<StateError>());
          }
          await laterAck;
          await suspension;

          final rejectedIds = rejected.map((track) => track.id).toSet();
          final firstAckEntries = (payloads.first['entries'] as List)
              .cast<Map>();
          expect(
            firstAckEntries.where(
              (entry) => rejectedIds.contains((entry['track'] as Map)['id']),
            ),
            isEmpty,
          );
          expect(payloads, hasLength(greaterThanOrEqualTo(3)));
          // The failed admission payload itself is allowed to contain the
          // candidate. Every subsequent unrelated write must exclude it or
          // retain only a terminal, non-eligible representation.
          for (final payload in payloads.skip(2)) {
            for (final raw in (payload['entries'] as List).cast<Map>()) {
              if (rejectedIds.contains((raw['track'] as Map)['id'])) {
                expect(raw['status'], 'failed');
                expect(raw['systemInterrupted'], isNot(true));
              }
            }
          }
          for (final track in rejected) {
            final failed = downloader.entryFor(track)!;
            expect(failed.status, OfflineDownloadStatus.failed);
            expect(failed.systemInterrupted, isFalse);
            expect(failed.isActive, isFalse);
          }
          final saved = await manifest(directory);
          for (final raw in (saved['entries'] as List).cast<Map>()) {
            if (rejectedIds.contains((raw['track'] as Map)['id'])) {
              expect(raw['status'], 'failed');
              expect(raw['systemInterrupted'], isNot(true));
            }
          }
        }, createFile: io.createFile);

        await proveColdRecoveryRejects(rejected);
      },
    );
  }
}

Future<void> _until(bool Function() predicate) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (!predicate()) {
    if (DateTime.now().isAfter(deadline)) {
      throw StateError('Admission did not reach the expected staged state');
    }
    await Future<void>.delayed(Duration.zero);
  }
}

final class _ManifestIO extends IOOverrides {
  Future<void> Function(String contents)? beforeWrite;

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
  final _ManifestIO observer;

  @override
  String get path => file.path;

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
  Future<File> rename(String newPath) => file.rename(newPath);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
