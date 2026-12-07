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

final _audio = List<int>.generate(8192, (index) => (index * 17) % 251);

MusicTrack _track(String id) => MusicTrack(
  id: '115:$id',
  sourceId: id,
  sourceType: MusicSourceType.cloud115,
  title: 'Foreground $id',
  extension: 'flac',
  fileSize: _audio.length,
  sha1: sha1.convert(_audio).toString(),
  modifiedAt: 123,
);

final class _ManifestOverrides extends IOOverrides {
  Future<void> Function()? beforeWrite;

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
    await observer.beforeWrite?.call();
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
    'offline-foreground-tests',
  );
  late Directory fixture;
  late Directory directory;
  late List<OfflineDownloadManager> managers;
  late List<Completer<void>> barriers;
  late List<_ManifestOverrides> observers;
  late List<String> resolutions;
  late List<Uri> requests;
  String? account;
  var epoch = 0;
  int? authorization;

  Completer<void> gate() {
    final result = Completer<void>();
    barriers.add(result);
    return result;
  }

  OfflineDownloadManager manager() {
    final result = OfflineDownloadManager(
      directory: directory,
      accountId: () => account,
      sessionEpoch: () => epoch,
      authorizationGeneration: () => authorization,
      executionPermitted: false,
      resolveSource: (track, _) async {
        resolutions.add(track.id);
        return PlaybackSource(
          trackId: track.id,
          uri: Uri.https('foreground.invalid', '/${track.sourceId}'),
        );
      },
      clientFactory: () => MockClient.streaming((request, _) async {
        requests.add(request.url);
        return http.StreamedResponse(
          Stream.value(_audio),
          200,
          contentLength: _audio.length,
        );
      }),
      networkTimeout: const Duration(seconds: 5),
    );
    managers.add(result);
    return result;
  }

  _ManifestOverrides observer() {
    final result = _ManifestOverrides();
    observers.add(result);
    return result;
  }

  OfflineDownload entry(OfflineDownloadManager downloader, String id) =>
      downloader.entries.singleWhere((value) => value.track.id == '115:$id');

  Future<void> remainsPending(Future<void> operation) async {
    var done = false;
    unawaited(
      operation.then<void>(
        (_) => done = true,
        onError: (Object _, StackTrace _) => done = true,
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(done, isFalse);
  }

  setUp(() async {
    await Directory(workspaceRoot).create(recursive: true);
    fixture = await Directory(workspaceRoot).createTemp('case-');
    directory = Directory(p.join(fixture.path, 'offline'));
    managers = [];
    barriers = [];
    observers = [];
    resolutions = [];
    requests = [];
    account = 'account-a';
    epoch = 0;
    authorization = 11;
  });

  tearDown(() async {
    for (final value in observers) {
      value.beforeWrite = null;
    }
    for (final barrier in barriers) {
      if (!barrier.isCompleted) barrier.complete();
    }
    try {
      for (final downloader in managers.reversed) {
        await downloader.close();
      }
    } finally {
      if (!p.isWithin(p.normalize(workspaceRoot), p.normalize(fixture.path))) {
        throw StateError('Foreground test cleanup escaped its fixture');
      }
      if (await fixture.exists()) await fixture.delete(recursive: true);
    }
  });

  test(
    'activation without an account permits a later explicit login admission',
    () async {
      account = null;
      authorization = null;
      final downloader = manager();
      await downloader.initialize();
      expect(downloader.executionPermitted, isFalse);
      await downloader.resumeForegroundExecution();
      expect(downloader.executionPermitted, isTrue);
      expect(account, isNull);
      expect(authorization, isNull);
      expect(resolutions, isEmpty);
      expect(requests, isEmpty);

      account = 'account-a';
      authorization = 11;
      epoch++;
      await downloader.enqueue(_track('after-login'));
      await downloader.waitForIdle();
      expect(entry(downloader, 'after-login').isComplete, isTrue);

      account = 'account-b';
      authorization = 22;
      epoch++;
      downloader.cancelForSessionChange();
      expect(downloader.executionPermitted, isTrue);
      await downloader.enqueue(_track('next-login'));
      await downloader.waitForIdle();
      expect(entry(downloader, 'next-login').isComplete, isTrue);
      expect(resolutions, ['115:after-login', '115:next-login']);
    },
  );

  test(
    'only current-authority queued tasks resume and user intent is unchanged',
    () async {
      final downloader = manager();
      await downloader.enqueue(_track('old-generation'));
      account = 'account-b';
      authorization = 22;
      epoch++;
      await downloader.enqueue(_track('other-account'));
      account = 'account-a';
      authorization = 12;
      epoch++;
      await downloader.enqueueBatch([
        _track('current'),
        _track('paused'),
        _track('cancelled'),
      ]);
      await downloader.pause(entry(downloader, 'paused').id);
      await downloader.cancel(entry(downloader, 'cancelled').id);
      final before = {
        for (final value in downloader.entries)
          value.id: (value.intent, value.intentRevision, value.queueOrdinal),
      };
      await downloader.resumeForegroundExecution();
      await downloader.waitForIdle();
      expect(resolutions, ['115:current']);
      expect(entry(downloader, 'current').isComplete, isTrue);
      for (final id in ['old-generation', 'other-account']) {
        final retained = entry(downloader, id);
        expect(retained.status, OfflineDownloadStatus.queued);
        expect(retained.intent, OfflineDownloadIntent.running);
        expect(retained.systemInterrupted, isTrue);
        expect(retained.executionAttempt, 0);
      }
      expect(entry(downloader, 'paused').isPaused, isTrue);
      expect(
        entry(downloader, 'cancelled').status,
        OfflineDownloadStatus.cancelled,
      );
      for (final value in downloader.entries) {
        expect((
          value.intent,
          value.intentRevision,
          value.queueOrdinal,
        ), before[value.id]);
      }
    },
  );

  test(
    'no-account and unconfirmed authorization preserve interrupted intent',
    () async {
      final downloader = manager();
      await downloader.enqueue(_track('waiting'));
      final original = entry(downloader, 'waiting');
      account = null;
      authorization = null;
      epoch++;
      await downloader.resumeForegroundExecution();
      await downloader.waitForIdle();
      expect(downloader.executionPermitted, isTrue);
      expect(entry(downloader, 'waiting').systemInterrupted, isTrue);
      expect(
        entry(downloader, 'waiting').intentRevision,
        original.intentRevision,
      );
      expect(resolutions, isEmpty);
      account = 'account-a';
      epoch++;
      await downloader.resumeForegroundExecution();
      await downloader.waitForIdle();
      expect(resolutions, isEmpty);
      expect(entry(downloader, 'waiting').systemInterrupted, isTrue);
      authorization = 11;
      epoch++;
      await downloader.resumeForegroundExecution();
      await downloader.waitForIdle();
      expect(entry(downloader, 'waiting').isComplete, isTrue);
      expect(resolutions, ['115:waiting']);
    },
  );

  test(
    'foreground activation replaces a previous session-scoped system permit',
    () async {
      final downloader = manager();
      await downloader.resumeAfterSystem(
        accountId: 'account-a',
        sessionEpoch: epoch,
        authorizationGeneration: 11,
      );
      await downloader.resumeForegroundExecution();
      account = 'account-b';
      authorization = 22;
      epoch++;
      downloader.cancelForSessionChange();
      expect(downloader.executionPermitted, isTrue);
      await downloader.enqueue(_track('foreground-permit'));
      await downloader.waitForIdle();
      expect(entry(downloader, 'foreground-permit').isComplete, isTrue);
    },
  );

  test('concurrent and notification reentry share the current authority acknowledgement', () async {
    final io = observer();
    await IOOverrides.runZoned(() async {
      final downloader = manager();
      await downloader.enqueue(_track('previous-account'));
      final entered = gate();
      final release = gate();
      io.beforeWrite = () async {
        io.beforeWrite = null;
        entered.complete();
        await release.future;
      };
      Future<void>? reentered;
      downloader.addListener(() {
        reentered ??= downloader.resumeForegroundExecution();
      });
      final first = downloader.resumeForegroundExecution();
      expect(identical(first, downloader.resumeForegroundExecution()), isTrue);
      await entered.future;
      account = 'account-b';
      authorization = 22;
      epoch++;
      final refreshed = downloader.resumeForegroundExecution();
      expect(identical(first, refreshed), isTrue);
      release.complete();
      await first;
      expect(identical(first, reentered), isTrue);
      await downloader.waitForIdle();
      expect(downloader.executionPermitted, isTrue);
      expect(resolutions, isEmpty);
      expect(entry(downloader, 'previous-account').systemInterrupted, isTrue);
      await downloader.enqueue(_track('current-account'));
      await downloader.waitForIdle();
      expect(entry(downloader, 'current-account').isComplete, isTrue);
    }, createFile: io.createFile);
  });

  test(
    'failed permit persistence stops execution and retries on the same manager',
    () async {
      final io = observer();
      await IOOverrides.runZoned(() async {
        final downloader = manager();
        await downloader.enqueue(_track('retry'));
        final original = entry(downloader, 'retry');
        io.beforeWrite = () async {
          io.beforeWrite = null;
          throw const FileSystemException('private destination');
        };
        await expectLater(
          downloader.resumeForegroundExecution(),
          throwsA(
            isA<StateError>().having(
              (error) => error.message,
              'safe message',
              '前台下载执行许可未能确认，请重试',
            ),
          ),
        );
        expect(downloader.executionPermitted, isFalse);
        expect(entry(downloader, 'retry').systemInterrupted, isTrue);
        expect(
          entry(downloader, 'retry').intentRevision,
          original.intentRevision,
        );
        expect(resolutions, isEmpty);
        expect(requests, isEmpty);
        await downloader.resumeForegroundExecution();
        await downloader.waitForIdle();
        expect(entry(downloader, 'retry').isComplete, isTrue);
        expect(managers, [downloader]);
      }, createFile: io.createFile);
    },
  );

  test('an account change without a newer explicit request rejects the pending grant', () async {
    final io = observer();
    await IOOverrides.runZoned(() async {
      final downloader = manager();
      await downloader.enqueue(_track('unconfirmed-session'));
      final entered = gate();
      final release = gate();
      io.beforeWrite = () async {
        io.beforeWrite = null;
        entered.complete();
        await release.future;
      };
      final resuming = downloader.resumeForegroundExecution();
      final rejected = expectLater(resuming, throwsStateError);
      await entered.future;
      account = 'account-b';
      authorization = 22;
      epoch++;
      release.complete();
      await rejected;
      expect(downloader.executionPermitted, isFalse);
      expect(
        entry(downloader, 'unconfirmed-session').systemInterrupted,
        isTrue,
      );
      expect(
        entry(downloader, 'unconfirmed-session').intent,
        OfflineDownloadIntent.running,
      );
      expect(resolutions, isEmpty);
      await downloader.resumeForegroundExecution();
      expect(downloader.executionPermitted, isTrue);
      await downloader.waitForIdle();
      expect(resolutions, isEmpty);
      expect(
        entry(downloader, 'unconfirmed-session').systemInterrupted,
        isTrue,
      );
    }, createFile: io.createFile);
  });

  test(
    'system suspension revokes a pending foreground grant and drains its write',
    () async {
      final io = observer();
      await IOOverrides.runZoned(() async {
        final downloader = manager();
        await downloader.enqueue(_track('suspended'));
        final entered = gate();
        final release = gate();
        io.beforeWrite = () async {
          io.beforeWrite = null;
          entered.complete();
          await release.future;
        };
        final resuming = downloader.resumeForegroundExecution();
        final rejected = expectLater(resuming, throwsStateError);
        await entered.future;
        final suspending = downloader.suspendForSystem();
        expect(
          identical(resuming, downloader.resumeForegroundExecution()),
          isTrue,
        );
        await remainsPending(suspending);
        release.complete();
        await Future.wait([suspending, rejected]);
        await downloader.waitForIdle();
        expect(downloader.executionPermitted, isFalse);
        expect(entry(downloader, 'suspended').systemInterrupted, isTrue);
        expect(
          entry(downloader, 'suspended').intent,
          OfflineDownloadIntent.running,
        );
        expect(resolutions, isEmpty);
        expect(requests, isEmpty);
      }, createFile: io.createFile);
    },
  );

  test('close waits for accepted foreground writes and preserves their running intent', () async {
    final io = observer();
    await IOOverrides.runZoned(() async {
      final downloader = manager();
      await downloader.enqueue(_track('closing'));
      final entered = gate();
      final release = gate();
      io.beforeWrite = () async {
        io.beforeWrite = null;
        entered.complete();
        await release.future;
      };
      final resuming = downloader.resumeForegroundExecution();
      final rejected = expectLater(resuming, throwsStateError);
      await entered.future;
      final closing = downloader.close();
      await remainsPending(closing);
      release.complete();
      await Future.wait([closing, rejected]);
      expect(downloader.connectionState, OfflineConnectionState.closed);
      await expectLater(
        downloader.resumeForegroundExecution(),
        throwsStateError,
      );
      expect(resolutions, isEmpty);
      expect(requests, isEmpty);
      final reopened = manager();
      await reopened.initialize();
      final restored = entry(reopened, 'closing');
      expect(restored.status, OfflineDownloadStatus.queued);
      expect(restored.intent, OfflineDownloadIntent.running);
      expect(restored.systemInterrupted, isTrue);
    }, createFile: io.createFile);
  });

  test(
    'maintenance rejects a foreground grant before its own drain settles',
    () async {
      final io = observer();
      await IOOverrides.runZoned(() async {
        final downloader = manager();
        await downloader.enqueue(_track('maintenance'));
        final entered = gate();
        final release = gate();
        io.beforeWrite = () async {
          io.beforeWrite = null;
          entered.complete();
          await release.future;
        };
        final draining = downloader.drainForMaintenance();
        await entered.future;
        await expectLater(
          downloader.resumeForegroundExecution(),
          throwsStateError,
        );
        expect(downloader.executionPermitted, isFalse);
        release.complete();
        await draining;
        expect(resolutions, isEmpty);
        expect(
          entry(downloader, 'maintenance').intent,
          OfflineDownloadIntent.running,
        );
        await downloader.resumeForegroundExecution();
        await downloader.waitForIdle();
        expect(entry(downloader, 'maintenance').isComplete, isTrue);
      }, createFile: io.createFile);
    },
  );

  test(
    'failed initialization stays unavailable without replacing its manager',
    () async {
      await directory.create(recursive: true);
      await File(p.join(directory.path, 'manifest.json'))
          .writeAsString('invalid');
      final downloader = manager();
      await expectLater(downloader.initialize(), throwsStateError);
      for (var attempt = 0; attempt < 2; attempt++) {
        await expectLater(
          downloader.resumeForegroundExecution(),
          throwsStateError,
        );
        expect(downloader.connectionState, OfflineConnectionState.unavailable);
        expect(downloader.executionPermitted, isFalse);
      }
      expect(managers, [downloader]);
      expect(resolutions, isEmpty);
      expect(requests, isEmpty);
      expect(
        await File(p.join(directory.path, 'manifest.json')).readAsString(),
        'invalid',
      );
    },
  );
}
