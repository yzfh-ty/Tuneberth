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
import 'package:tuneberth/features/offline/domain/offline_schedule_outbox.dart';
import 'package:tuneberth/features/playback/domain/playback_source.dart';

final _audio = List<int>.generate(32768, (index) => (index * 17) % 251);
final _digest = sha1.convert(_audio).toString();

MusicTrack _track(String name) => MusicTrack(
  id: '115:$name',
  sourceId: name,
  sourceType: MusicSourceType.cloud115,
  title: 'Durable schedule $name',
  extension: 'flac',
  fileSize: _audio.length,
  sha1: _digest,
  modifiedAt: 234,
);

void main() {
  late Directory directory;
  late List<OfflineDownloadManager> managers;
  late List<String> resolutions;
  late List<String> requests;
  late List<Completer<void>> gates;
  final workspaceRoot = p.normalize(
    p.join(
      Directory.current.absolute.path,
      'tmp',
      'validation',
      'durable-schedule-tests',
    ),
  );

  OfflineDownloadManager manager({
    bool executionPermitted = false,
    Future<PlaybackSource> Function(MusicTrack, bool)? resolve,
  }) {
    final downloader = OfflineDownloadManager(
      directory: directory,
      accountId: () => 'schedule-account',
      sessionEpoch: () => 0,
      authorizationGeneration: () => 23,
      executionPermitted: executionPermitted,
      resolveSource: (track, forceRefresh) async {
        resolutions.add(track.id);
        if (resolve != null) return resolve(track, forceRefresh);
        return PlaybackSource(
          trackId: track.id,
          uri: Uri.https('schedule.invalid', '/${track.sourceId}'),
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
      networkTimeout: const Duration(seconds: 3),
    );
    managers.add(downloader);
    return downloader;
  }

  Future<Map<String, dynamic>> manifest() async => jsonDecode(
    await File(p.join(directory.path, 'manifest.json')).readAsString(),
  ) as Map<String, dynamic>;

  Future<void> initializeAndAcknowledge(
    OfflineDownloadManager downloader,
  ) async {
    await downloader.initialize();
    final initial = await downloader.readPendingSchedule();
    if (initial != null) {
      await downloader.acknowledgeSchedule(initial.revision);
    }
  }

  Completer<void> gate() {
    final result = Completer<void>();
    gates.add(result);
    return result;
  }

  setUp(() async {
    await Directory(workspaceRoot).create(recursive: true);
    directory = await Directory(workspaceRoot).createTemp('case-');
    managers = [];
    resolutions = [];
    requests = [];
    gates = [];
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

  test('committed pending schedule survives owner restart without network authority', () async {
    final first = manager();
    await initializeAndAcknowledge(first);
    await first.enqueueBatch([_track('first'), _track('second')]);
    final original = (await first.readPendingSchedule())!;
    expect(original.targets.map((target) => target.entryId), [
      first.entryFor(_track('first'))!.id,
      first.entryFor(_track('second'))!.id,
    ]);
    expect(original.targets.every(first.acceptsScheduledTarget), isTrue);
    final saved = await manifest();
    expect(saved['version'], 2);
    expect(saved['scheduleRevision'], original.revision);
    expect(saved['scheduleAcknowledgedRevision'], lessThan(original.revision));
    expect(
      saved['intentCounter'],
      greaterThanOrEqualTo(original.targets.last.intentRevision),
    );
    await first.close();

    final restarted = manager();
    await restarted.initialize();
    final pending = (await restarted.readPendingSchedule())!;
    expect(pending.revision, original.revision);
    expect(pending.hasSameTargets(original), isTrue);
    expect(pending.targets.every(restarted.acceptsScheduledTarget), isTrue);
    expect(restarted.executionPermitted, isFalse);
    expect(resolutions, isEmpty);
    expect(requests, isEmpty);
    await restarted.acknowledgeSchedule(pending.revision);
    await restarted.close();

    final acknowledgedRestart = manager();
    await acknowledgedRestart.initialize();
    expect(await acknowledgedRestart.readPendingSchedule(), isNull);
    expect(acknowledgedRestart.entries, hasLength(2));
    expect(resolutions, isEmpty);
  });

  test('old ACK cannot clear a newer durable pause and old task payload is rejected', () async {
    final downloader = manager();
    await initializeAndAcknowledge(downloader);
    await downloader.enqueue(_track('paused'));
    final running = (await downloader.readPendingSchedule())!;
    final oldTarget = running.targets.single;
    await downloader.pause(oldTarget.entryId);
    final paused = (await downloader.readPendingSchedule())!;
    expect(paused.revision, greaterThan(running.revision));
    expect(paused.targets, isEmpty);
    expect(downloader.acceptsScheduledTarget(oldTarget), isFalse);
    final entry = downloader.entries.single;
    expect(entry.intent, OfflineDownloadIntent.paused);
    expect(entry.intentRevision, greaterThan(oldTarget.intentRevision));
    await downloader.acknowledgeSchedule(running.revision);
    final stillPending = (await downloader.readPendingSchedule())!;
    expect(stillPending.revision, paused.revision);
    expect(stillPending.targets, isEmpty);
    await downloader.acknowledgeSchedule(paused.revision);
    expect(await downloader.readPendingSchedule(), isNull);
    expect(resolutions, isEmpty);
  });

  test(
    'only an actually delivered committed revision can be acknowledged',
    () async {
      final downloader = manager();
      await initializeAndAcknowledge(downloader);
      await downloader.enqueue(_track('undelivered'));
      final revision = (await manifest())['scheduleRevision'] as int;
      await expectLater(
        downloader.acknowledgeSchedule(revision),
        throwsStateError,
      );
      final delivered = (await downloader.readPendingSchedule())!;
      expect(delivered.revision, revision);
      await expectLater(
        downloader.acknowledgeSchedule(revision + 1),
        throwsStateError,
      );
      await downloader.acknowledgeSchedule(revision);
      expect(await downloader.readPendingSchedule(), isNull);
    },
  );

  test('remove and admit same content after restart cannot reuse the old intent identity', () async {
    final first = manager();
    await initializeAndAcknowledge(first);
    await first.enqueue(_track('recreated'));
    final original = (await first.readPendingSchedule())!;
    final stale = original.targets.single;
    await first.remove(stale.entryId);
    final removed = (await first.readPendingSchedule())!;
    expect(removed.targets, isEmpty);
    expect(removed.revision, greaterThan(original.revision));
    expect(first.entries, isEmpty);
    expect(first.acceptsScheduledTarget(stale), isFalse);
    await first.close();

    final restarted = manager();
    await restarted.initialize();
    await restarted.enqueue(_track('recreated'));
    final replacement = (await restarted.readPendingSchedule())!;
    final current = replacement.targets.single;
    expect(current.entryId, stale.entryId);
    expect(current.intentRevision, greaterThan(stale.intentRevision));
    expect(current.queueOrdinal, greaterThan(stale.queueOrdinal));
    expect(replacement.revision, greaterThan(removed.revision));
    expect(restarted.acceptsScheduledTarget(stale), isFalse);
    expect(restarted.acceptsScheduledTarget(current), isTrue);
    expect(resolutions, isEmpty);
  });

  test('system stop and restart preserve FIFO while explicit resume moves to the tail', () async {
    final first = manager();
    await initializeAndAcknowledge(first);
    await first.enqueueBatch([_track('a'), _track('b'), _track('c')]);
    final before = {for (final entry in first.entries) entry.track.id: entry};
    await first.pause(before[_track('b').id]!.id);
    await first.enqueue(_track('d'));
    await first.resume(before[_track('b').id]!.id);
    final expectedIds = ['a', 'c', 'd', 'b'];
    final ordered = (await first.readPendingSchedule())!;
    expect(ordered.targets.map((target) => target.entryId), [
      for (final name in expectedIds) first.entryFor(_track(name))!.id,
    ]);
    expect(
      first.entryFor(_track('b'))!.queueOrdinal,
      greaterThan(first.entryFor(_track('d'))!.queueOrdinal),
    );
    final durableOrder = {
      for (final entry in first.entries) entry.id: entry.queueOrdinal,
    };
    final durableIntents = {
      for (final entry in first.entries) entry.id: entry.intentRevision,
    };
    await first.suspendForSystem();
    await first.close();

    final restarted = manager();
    await restarted.initialize();
    final restored = (await restarted.readPendingSchedule())!;
    expect(restored.hasSameTargets(ordered), isTrue);
    for (final entry in restarted.entries) {
      expect(entry.queueOrdinal, durableOrder[entry.id]);
      expect(entry.intentRevision, durableIntents[entry.id]);
      expect(entry.intent, OfflineDownloadIntent.running);
    }
    await restarted.resumeAfterSystem(
      accountId: 'schedule-account',
      sessionEpoch: 0,
      authorizationGeneration: 23,
    );
    await restarted.waitForIdle();
    expect(resolutions, [for (final name in expectedIds) _track(name).id]);
    expect(restarted.entries.every((entry) => entry.isComplete), isTrue);
    final attempts = [
      for (final name in expectedIds)
        restarted.entryFor(_track(name))!.executionAttempt,
    ];
    expect(attempts.every((attempt) => attempt > 0), isTrue);
    expect(attempts, orderedEquals([...attempts]..sort()));
    expect(attempts.toSet(), hasLength(expectedIds.length));
    expect((await restarted.readPendingSchedule())!.targets, isEmpty);
  });

  test(
    'explicit retry receives a fresh durable intent and joins the queue tail',
    () async {
      final downloader = manager();
      await initializeAndAcknowledge(downloader);
      await downloader.enqueueBatch([_track('retry'), _track('waiting')]);
      final initial = downloader.entryFor(_track('retry'))!;
      await downloader.cancel(initial.id);
      final cancelled = downloader.entryFor(_track('retry'))!;
      expect(cancelled.intent, OfflineDownloadIntent.cancelled);
      expect(cancelled.intentRevision, greaterThan(initial.intentRevision));
      await downloader.retry(initial.id);
      final retried = downloader.entryFor(_track('retry'))!;
      expect(retried.intent, OfflineDownloadIntent.running);
      expect(retried.intentRevision, greaterThan(cancelled.intentRevision));
      expect(retried.queueOrdinal, greaterThan(initial.queueOrdinal));
      final scheduled = (await downloader.readPendingSchedule())!;
      expect(scheduled.targets.map((target) => target.entryId), [
        downloader.entryFor(_track('waiting'))!.id,
        retried.id,
      ]);
    },
  );

  test('legacy active tasks require explicit retry rather than acquiring background intent', () async {
    final first = manager();
    await first.enqueueBatch([
      _track('legacy-queued'),
      _track('legacy-downloading'),
      _track('legacy-verifying'),
      _track('legacy-paused'),
      _track('legacy-cancelled'),
    ]);
    await first.close();
    final saved = await manifest();
    final records = [
      for (final raw in saved['entries'] as List)
        Map<String, dynamic>.from(raw as Map)
          ..remove('intent')
          ..remove('intentRevision')
          ..remove('queueOrdinal')
          ..remove('executionAttempt')
          ..remove('systemInterrupted'),
    ];
    const statuses = [
      'queued',
      'downloading',
      'verifying',
      'paused',
      'cancelled',
    ];
    for (var index = 0; index < records.length; index++) {
      records[index]['status'] = statuses[index];
    }
    await File(p.join(directory.path, 'manifest.json')).writeAsString(
      jsonEncode({'version': 1, 'entries': records}),
      flush: true,
    );

    final restored = manager();
    await restored.initialize();
    expect(
      restored.entries
          .take(3)
          .every((entry) => entry.status == OfflineDownloadStatus.failed),
      isTrue,
    );
    expect(restored.entryFor(_track('legacy-paused'))!.isPaused, isTrue);
    expect(
      restored.entryFor(_track('legacy-cancelled'))!.status,
      OfflineDownloadStatus.cancelled,
    );
    expect(
      restored.entries.every((entry) => entry.intentRevision == 0),
      isTrue,
    );
    final migratedPlan = await restored.readPendingSchedule();
    expect(migratedPlan?.targets ?? [], isEmpty);
    await restored.resumeAfterSystem(
      accountId: 'schedule-account',
      sessionEpoch: 0,
      authorizationGeneration: 23,
    );
    await restored.waitForIdle();
    expect(resolutions, isEmpty);
    expect(requests, isEmpty);
    await restored.suspendForSystem();
    final legacy = restored.entryFor(_track('legacy-queued'))!;
    await restored.retry(legacy.id);
    final admitted = restored.entryFor(_track('legacy-queued'))!;
    expect(admitted.intentRevision, greaterThan(0));
    expect(admitted.queueOrdinal, greaterThan(0));
    expect(admitted.authorizationGeneration, 23);
    expect(
      (await restored.readPendingSchedule())!.targets.single.entryId,
      admitted.id,
    );
    expect(resolutions, isEmpty);
    expect((await manifest())['version'], 2);
  });

  test(
    'failed manifest commit never exposes an unconfirmed task to the scheduler',
    () async {
      final downloader = manager();
      await initializeAndAcknowledge(downloader);
      await downloader.enqueue(_track('committed'));
      final committed = (await downloader.readPendingSchedule())!;
      final io = _ManifestIO()
        ..beforeWrite = (_) async =>
            throw const FileSystemException('injected manifest failure');
      await IOOverrides.runZoned(() async {
        await expectLater(
          downloader.enqueue(_track('unconfirmed')),
          throwsStateError,
        );
        final stillCommitted = (await downloader.readPendingSchedule())!;
        expect(stillCommitted.revision, committed.revision);
        expect(stillCommitted.hasSameTargets(committed), isTrue);
        final unconfirmed = downloader.entryFor(_track('unconfirmed'))!;
        expect(
          downloader.acceptsScheduledTarget(
            OfflineScheduleTarget(
              entryId: unconfirmed.id,
              intentRevision: unconfirmed.intentRevision,
              queueOrdinal: unconfirmed.queueOrdinal,
              accountId: unconfirmed.accountId,
              authorizationGeneration: unconfirmed.authorizationGeneration,
            ),
          ),
          isFalse,
        );
        expect((await manifest())['scheduleRevision'], committed.revision);
      }, createFile: io.createFile);
      expect(resolutions, isEmpty);
      expect(requests, isEmpty);
    },
  );

  test('in-memory admission cannot authorize a scheduled payload before rename commits', () async {
    final downloader = manager();
    await initializeAndAcknowledge(downloader);
    final entered = gate();
    final release = gate();
    var block = true;
    final io = _ManifestIO()
      ..beforeRename = (_) async {
        if (!block) return;
        block = false;
        entered.complete();
        await release.future;
      };
    await IOOverrides.runZoned(() async {
      final admission = downloader.enqueue(_track('pending-rename'));
      await entered.future;
      final entry = downloader.entryFor(_track('pending-rename'))!;
      final payload = OfflineScheduleTarget(
        entryId: entry.id,
        intentRevision: entry.intentRevision,
        queueOrdinal: entry.queueOrdinal,
        accountId: entry.accountId,
        authorizationGeneration: entry.authorizationGeneration,
      );
      expect(downloader.acceptsScheduledTarget(payload), isFalse);
      release.complete();
      await admission;
      expect(downloader.acceptsScheduledTarget(payload), isTrue);
    }, createFile: io.createFile);
    expect(resolutions, isEmpty);
  });

  test('each execution attempt is durably identified before resolving network source', () async {
    final attemptsObservedAtResolve = <int>[];
    final downloader = manager(
      resolve: (track, _) async {
        final saved = await manifest();
        final raw = (saved['entries'] as List).cast<Map>().singleWhere(
          (entry) => (entry['track'] as Map)['id'] == track.id,
        );
        final attempt = raw['executionAttempt'] as int;
        expect(attempt, greaterThan(0));
        expect(saved['executionCounter'], greaterThanOrEqualTo(attempt));
        attemptsObservedAtResolve.add(attempt);
        return PlaybackSource(
          trackId: track.id,
          uri: Uri.https('schedule.invalid', '/${track.sourceId}'),
        );
      },
    );
    await initializeAndAcknowledge(downloader);
    await downloader.enqueueBatch([_track('attempt-a'), _track('attempt-b')]);
    expect(
      downloader.entries.every((entry) => entry.executionAttempt == 0),
      isTrue,
    );
    await downloader.resumeAfterSystem(
      accountId: 'schedule-account',
      sessionEpoch: 0,
      authorizationGeneration: 23,
    );
    await downloader.waitForIdle();
    expect(attemptsObservedAtResolve, hasLength(2));
    expect(
      attemptsObservedAtResolve.last,
      greaterThan(attemptsObservedAtResolve.first),
    );
    expect(requests, hasLength(2));
    expect(downloader.entries.every((entry) => entry.isComplete), isTrue);
  });

  final corruptSchedulingRecords =
      <String, void Function(Map<String, dynamic>)>{
        'missing global intent counter': (record) =>
            record.remove('intentCounter'),
        'intent counter behind admitted tasks': (record) =>
            record['intentCounter'] = 0,
        'negative execution counter': (record) =>
            record['executionCounter'] = -1,
        'unsafe integer counter': (record) => record['intentCounter'] =
            OfflineScheduleSnapshot.maximumCounter + 1,
        'zero scheduling revision': (record) => record['scheduleRevision'] = 0,
        'ACK beyond committed scheduling revision': (record) =>
            record['scheduleAcknowledgedRevision'] =
                (record['scheduleRevision'] as int) + 1,
        'missing task intent': (record) =>
            ((record['entries'] as List).last as Map).remove('intent'),
        'unknown task intent': (record) =>
            ((record['entries'] as List).last as Map)['intent'] = 'removed',
        'active task without intent revision': (record) =>
            ((record['entries'] as List).last as Map)['intentRevision'] = 0,
        'active task without queue order': (record) =>
            ((record['entries'] as List).last as Map)['queueOrdinal'] = 0,
        'execution attempt beyond durable counter': (record) =>
            ((record['entries'] as List).last as Map)['executionAttempt'] =
                (record['executionCounter'] as int) + 1,
        'duplicate durable intent revisions': (record) {
          final entries = (record['entries'] as List).cast<Map>();
          entries.last['intentRevision'] = entries.first['intentRevision'];
          entries.last['queueOrdinal'] = entries.first['queueOrdinal'];
        },
        'duplicate durable queue order': (record) {
          final entries = (record['entries'] as List).cast<Map>();
          entries.last['queueOrdinal'] = entries.first['queueOrdinal'];
        },
        'inconsistent intent and paused execution': (record) {
          final entry = (record['entries'] as List).last as Map;
          entry['status'] = 'paused';
          entry.remove('systemInterrupted');
        },
      };

  for (final corruption in corruptSchedulingRecords.entries) {
    test(
      'v2 ${corruption.key} fails before rewriting or deleting managed data',
      () async {
        final first = manager();
        await first.enqueueBatch([
          _track('valid-first'),
          _track('invalid-second'),
        ]);
        await first.close();
        final saved = await manifest();
        corruption.value(saved);
        final original = utf8.encode(jsonEncode(saved));
        final manifestFile = File(p.join(directory.path, 'manifest.json'));
        await manifestFile.writeAsBytes(original, flush: true);
        final orphan = File(p.join(directory.path, '${'e' * 64}.flac.part'));
        const retained = [1, 2, 3, 4];
        await orphan.writeAsBytes(retained, flush: true);

        final restored = manager();
        await expectLater(restored.initialize(), throwsA(anything));
        expect(await manifestFile.readAsBytes(), original);
        expect(await orphan.readAsBytes(), retained);
        expect(resolutions, isEmpty);
        expect(requests, isEmpty);
        await restored.close();
        expect(await manifestFile.readAsBytes(), original);
        expect(await orphan.readAsBytes(), retained);
      },
    );
  }

  test('exhausted execution identity fails the task without starting a network writer', () async {
    final first = manager();
    await first.enqueue(_track('attempt-exhausted'));
    await first.close();
    final saved = await manifest();
    saved['executionCounter'] = OfflineScheduleSnapshot.maximumCounter;
    await File(p.join(directory.path, 'manifest.json'))
        .writeAsString(jsonEncode(saved), flush: true);
    final restored = manager();
    await restored.initialize();
    await restored.resumeAfterSystem(
      accountId: 'schedule-account',
      sessionEpoch: 0,
      authorizationGeneration: 23,
    );
    await restored.waitForIdle();
    expect(restored.entries.single.status, OfflineDownloadStatus.failed);
    expect(restored.entries.single.executionAttempt, 0);
    expect(resolutions, isEmpty);
    expect(requests, isEmpty);
  });
}

/// Faults real manifest operations while preserving the manager's production
/// serialization, filesystem rename and committed-snapshot publication.
final class _ManifestIO extends IOOverrides {
  Future<void> Function(String contents)? beforeWrite;
  Future<void> Function(String contents)? beforeRename;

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
  String _contents = '';

  @override
  String get path => file.path;

  @override
  Future<File> writeAsString(
    String contents, {
    FileMode mode = FileMode.write,
    Encoding encoding = utf8,
    bool flush = false,
  }) async {
    _contents = contents;
    await observer.beforeWrite?.call(contents);
    return file.writeAsString(
      contents,
      mode: mode,
      encoding: encoding,
      flush: flush,
    );
  }

  @override
  Future<File> rename(String newPath) async {
    await observer.beforeRename?.call(_contents);
    return file.rename(newPath);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
