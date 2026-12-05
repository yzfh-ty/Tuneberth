import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/offline/data/offline_download_manager.dart';
import 'package:tuneberth/features/offline/domain/offline_download.dart';
import 'package:tuneberth/features/offline/domain/offline_schedule_outbox.dart';
import 'package:tuneberth/features/playback/domain/playback_source.dart';

final _audio = List<int>.generate(16384, (index) => index % 251);

MusicTrack _track(String id) => MusicTrack(
  id: '115:$id',
  sourceId: id,
  sourceType: MusicSourceType.cloud115,
  title: id,
  extension: 'flac',
  fileSize: _audio.length,
  sha1: sha1.convert(_audio).toString(),
);

final class _AdmissionBarrier extends IOOverrides {
  bool armed = false;
  final entered = Completer<void>();
  final release = Completer<void>();

  @override
  File createFile(String path) {
    final file = super.createFile(path);
    return path.endsWith('manifest.json.tmp')
        ? _BarrierFile(file, () async {
            if (!armed) return;
            armed = false;
            entered.complete();
            await release.future;
          })
        : file;
  }
}

final class _BarrierFile implements File {
  _BarrierFile(this.file, this.beforeWrite);
  final File file;
  final Future<void> Function() beforeWrite;
  @override
  String get path => file.path;
  @override
  Future<File> writeAsString(
    String contents, {
    FileMode mode = FileMode.write,
    Encoding encoding = utf8,
    bool flush = false,
  }) async {
    await beforeWrite();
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
  late Directory directory;
  late OfflineDownloadManager manager;
  late List<String> resolutions;
  late List<String> requests;
  late List<Completer<void>> pendingGates;
  Future<void> Function()? beforePublication;
  var failCatalog = false;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('tuneberth-host-fence-');
    resolutions = [];
    requests = [];
    pendingGates = [];
    beforePublication = null;
    failCatalog = false;
    manager = OfflineDownloadManager(
      directory: directory,
      accountId: () => 'alice',
      sessionEpoch: () => 1,
      authorizationGeneration: () => 9,
      executionPermitted: false,
      resolveSource: (track, _) async {
        resolutions.add(track.id);
        return PlaybackSource(
          trackId: track.id,
          uri: Uri.https('host.invalid', '/${track.sourceId}'),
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
      onCompletedTracksChanged: (tracks) async {
        if (tracks.isNotEmpty && beforePublication != null) {
          final hook = beforePublication!;
          beforePublication = null;
          await hook();
        }
        if (failCatalog && tracks.isNotEmpty) {
          throw StateError('Injected catalog failure');
        }
      },
    );
  });

  tearDown(() async {
    for (final gate in pendingGates) {
      if (!gate.isCompleted) gate.complete();
    }
    await manager.close();
    await directory.delete(recursive: true);
  });

  Future<void> grant(Iterable<OfflineScheduleTarget> targets) =>
      manager.resumeAfterSystem(
        accountId: 'alice',
        sessionEpoch: 1,
        authorizationGeneration: 9,
        permittedTargets: targets,
      );

  test(
    'current committed schedule survives its outbox acknowledgement',
    () async {
      await manager.enqueue(_track('one'));
      final pending = (await manager.readPendingSchedule())!;
      await manager.acknowledgeSchedule(pending.revision);
      expect(await manager.readPendingSchedule(), isNull);
      final current = await manager.readCurrentSchedule();
      expect(current.revision, pending.revision);
      expect(current.hasSameTargets(pending), isTrue);
      expect(manager.acceptsScheduledTarget(current.targets.single), isTrue);
      expect(resolutions, isEmpty);
    },
  );

  test('successful single admission acknowledges the same intent replaced by system suspension', () async {
    final barrier = _AdmissionBarrier();
    pendingGates.add(barrier.release);
    await manager.initialize();
    await IOOverrides.runWithIOOverrides(() async {
      barrier.armed = true;
      final admitting = manager.enqueue(_track('during-stop'));
      await barrier.entered.future;
      final stopping = manager.suspendForSystem();
      expect(manager.entries.single.systemInterrupted, isTrue);
      barrier.release.complete();
      await admitting;
      await stopping;
      expect(manager.entries.single.status, OfflineDownloadStatus.queued);
      expect(manager.entries.single.systemInterrupted, isTrue);
      expect(resolutions, isEmpty);
      final saved = jsonDecode(
        await File('${directory.path}/manifest.json').readAsString(),
      ) as Map;
      expect((saved['entries'] as List).single['systemInterrupted'], isTrue);
      final current = await manager.readCurrentSchedule();
      expect(
        current.targets.single.intentRevision,
        manager.entries.single.intentRevision,
      );
    }, barrier);
  });

  test(
    'old host cannot execute a later admission or lend its network permit',
    () async {
      await manager.enqueue(_track('one'));
      final old = await manager.readCurrentSchedule();
      await grant(old.targets);
      await manager.waitForIdle();
      expect(manager.entryFor(_track('one'))!.isComplete, isTrue);
      await manager.enqueue(_track('two'));
      await manager.waitForIdle();
      expect(resolutions, ['115:one']);
      expect(requests, ['/one']);
      final waiting = manager.entryFor(_track('two'))!;
      expect(waiting.status, OfflineDownloadStatus.queued);
      expect(waiting.systemInterrupted, isTrue);
      final fresh = await manager.readCurrentSchedule();
      expect(fresh.revision, greaterThan(old.revision));
      await manager.suspendForSystem();
      await grant(fresh.targets);
      await manager.waitForIdle();
      expect(manager.entryFor(_track('two'))!.isComplete, isTrue);
      expect(resolutions, ['115:one', '115:two']);
    },
  );

  for (final failPublication in [false, true]) {
    test(
      'schedule readers await catalog ${failPublication ? 'rollback' : 'publication'} before exposing no running tasks',
      () async {
        final entered = Completer<void>();
        final release = Completer<void>();
        pendingGates.add(release);
        beforePublication = () async {
          entered.complete();
          await release.future;
          if (failPublication) throw StateError('Injected publication failure');
        };
        await manager.enqueue(_track('catalog'));
        final previous = (await manager.readPendingSchedule())!;
        await manager.acknowledgeSchedule(previous.revision);
        await grant(previous.targets);
        await entered.future;
        // The completed candidate is already renamed, but its catalog callback
        // still owns work. Empty replacement must not stop that very writer.
        expect(manager.hasPendingCatalogPublication, isTrue);
        final manifest = await File('${directory.path}/manifest.json')
            .readAsString();
        expect(manifest, contains('"status":"completed"'));
        var pendingReturned = false;
        var currentReturned = false;
        final pending = manager.readPendingSchedule().then((snapshot) {
          pendingReturned = true;
          return snapshot;
        });
        final current = manager.readCurrentSchedule().then((snapshot) {
          currentReturned = true;
          return snapshot;
        });
        await Future<void>.delayed(const Duration(milliseconds: 30));
        expect(pendingReturned, isFalse);
        expect(currentReturned, isFalse);
        release.complete();
        final delivered = (await pending)!;
        final committed = await current;
        await manager.waitForIdle();
        expect(manager.hasPendingCatalogPublication, isFalse);
        expect(delivered.revision, greaterThan(previous.revision));
        expect(delivered.targets, isEmpty);
        expect(committed.hasSameTargets(delivered), isTrue);
        expect(
          manager.entries.single.status,
          failPublication
              ? OfflineDownloadStatus.failed
              : OfflineDownloadStatus.completed,
        );
        await manager.acknowledgeSchedule(delivered.revision);
        expect(await manager.readPendingSchedule(), isNull);
        expect((await manager.readCurrentSchedule()).targets, isEmpty);
      },
    );
  }

  for (final change in ['pause-resume', 'cancel-retry', 'remove-readd']) {
    test('$change cannot reuse the prior same-content host identity', () async {
      final track = _track('same');
      await manager.enqueue(track);
      final stale = (await manager.readCurrentSchedule()).targets.single;
      final previousId = manager.entryFor(track)!.id;
      switch (change) {
        case 'pause-resume':
          await manager.pause(previousId);
          await manager.resume(previousId);
        case 'cancel-retry':
          await manager.cancel(previousId);
          await manager.retry(previousId);
        case 'remove-readd':
          await manager.remove(previousId);
          await manager.enqueue(track);
      }
      expect(manager.entryFor(track)!.id, previousId);
      expect(manager.acceptsScheduledTarget(stale), isFalse);
      await grant([stale]);
      await manager.waitForIdle();
      expect(resolutions, isEmpty);
      expect(requests, isEmpty);
      expect(manager.entryFor(track)!.status, OfflineDownloadStatus.queued);
      expect(manager.entryFor(track)!.systemInterrupted, isTrue);
      final fresh = (await manager.readCurrentSchedule()).targets.single;
      expect(fresh.intentRevision, greaterThan(stale.intentRevision));
      await manager.suspendForSystem();
      await grant([fresh]);
      await manager.waitForIdle();
      expect(manager.entryFor(track)!.isComplete, isTrue);
      expect(resolutions, ['115:same']);
    });
  }

  test('empty or differently scoped host targets authorize no task', () async {
    await manager.enqueue(_track('one'));
    final target = (await manager.readCurrentSchedule()).targets.single;
    final alternatives = [
      <OfflineScheduleTarget>[],
      [
        OfflineScheduleTarget(
          entryId: target.entryId,
          intentRevision: target.intentRevision,
          queueOrdinal: target.queueOrdinal,
          accountId: 'bob',
          authorizationGeneration: target.authorizationGeneration,
        ),
      ],
      [
        OfflineScheduleTarget(
          entryId: target.entryId,
          intentRevision: target.intentRevision,
          queueOrdinal: target.queueOrdinal,
          accountId: target.accountId,
          authorizationGeneration: 10,
        ),
      ],
      [
        OfflineScheduleTarget(
          entryId: target.entryId,
          intentRevision: target.intentRevision,
          queueOrdinal: target.queueOrdinal + 1,
          accountId: target.accountId,
          authorizationGeneration: target.authorizationGeneration,
        ),
      ],
    ];
    for (final targets in alternatives) {
      await grant(targets);
      await manager.waitForIdle();
      expect(resolutions, isEmpty);
      expect(manager.entries.single.systemInterrupted, isTrue);
      await manager.suspendForSystem();
    }
    await grant([target]);
    await manager.waitForIdle();
    expect(manager.entries.single.isComplete, isTrue);
  });

  test(
    'verified retry waits for a new host then repairs without another request',
    () async {
      final track = _track('repair');
      await manager.enqueue(track);
      final first = (await manager.readCurrentSchedule()).targets.single;
      failCatalog = true;
      await grant([first]);
      await manager.waitForIdle();
      expect(manager.entries.single.status, OfflineDownloadStatus.failed);
      expect(await File(manager.entries.single.filePath).readAsBytes(), _audio);
      failCatalog = false;
      await manager.retry(manager.entries.single.id);
      await manager.waitForIdle();
      final waiting = manager.entries.single;
      expect(waiting.status, OfflineDownloadStatus.queued);
      expect(waiting.systemInterrupted, isTrue);
      expect(waiting.intentRevision, greaterThan(first.intentRevision));
      expect(resolutions, ['115:repair']);
      final current = await manager.readCurrentSchedule();
      await manager.suspendForSystem();
      await grant(current.targets);
      await manager.waitForIdle();
      expect(manager.entries.single.isComplete, isTrue);
      expect(resolutions, ['115:repair']);
      expect(requests, ['/repair']);
    },
  );

  test(
    'batch admissions wait for fresh targets while an old host is permitted',
    () async {
      await grant(const []);
      final result = await manager.enqueueBatch([_track('one'), _track('two')]);
      expect(result.accepted, 2);
      await manager.waitForIdle();
      expect(resolutions, isEmpty);
      expect(manager.entries.every((entry) => entry.systemInterrupted), isTrue);
      final current = await manager.readCurrentSchedule();
      await manager.suspendForSystem();
      await grant(current.targets);
      await manager.waitForIdle();
      expect(manager.entries.every((entry) => entry.isComplete), isTrue);
      expect(resolutions, ['115:one', '115:two']);
    },
  );
}
