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

final _audio = List<int>.generate(32768, (index) => (index * 13) % 251);
const _prefixBytes = 4096;

MusicTrack _track(String id) => MusicTrack(
  id: '115:$id',
  sourceId: id,
  sourceType: MusicSourceType.cloud115,
  title: '系统执行 $id',
  extension: 'flac',
  fileSize: _audio.length,
  sha1: sha1.convert(_audio).toString(),
  modifiedAt: 456,
);

Future<void> _until(bool Function() done) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (!done()) {
    if (DateTime.now().isAfter(deadline)) fail('Execution did not settle');
    await Future<void>.delayed(const Duration(milliseconds: 2));
  }
}

final class _ManifestOverrides extends IOOverrides {
  final entered = Completer<void>();
  final release = Completer<void>();
  bool armed = false;
  @override
  File createFile(String path) {
    final file = super.createFile(path);
    return path.endsWith('manifest.json.tmp')
        ? _ManifestFile(file, () async {
            if (!armed) return;
            armed = false;
            entered.complete();
            await release.future;
          })
        : file;
  }
}

final class _ManifestFile implements File {
  _ManifestFile(this.file, this.beforeWrite);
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
  Future<File> rename(String newPath) => file.rename(newPath);
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _PromotionOverrides extends IOOverrides {
  final entered = Completer<void>();
  final release = Completer<void>();
  bool armed = false;
  @override
  File createFile(String path) {
    final file = super.createFile(path);
    return path.endsWith('.part.resume.json')
        ? _PromotionFile(file, () async {
            if (!armed) return;
            armed = false;
            entered.complete();
            await release.future;
          })
        : file;
  }
}

final class _PromotionFile implements File {
  _PromotionFile(this.file, this.beforeDelete);
  final File file;
  final Future<void> Function() beforeDelete;
  @override
  String get path => file.path;
  @override
  Future<bool> exists() => file.exists();
  @override
  Future<int> length() => file.length();
  @override
  Future<String> readAsString({Encoding encoding = utf8}) =>
      file.readAsString(encoding: encoding);
  @override
  Future<FileSystemEntity> delete({bool recursive = false}) async {
    await beforeDelete();
    return file.delete(recursive: recursive);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late Directory directory;
  late List<OfflineDownloadManager> managers;
  late List<Completer<void>> barriers;
  late List<StreamController<List<int>>> bodies;
  late List<String> resolutions;
  late List<String?> ranges;
  String? account = 'account-a';
  var epoch = 0;

  Completer<void> gate() {
    final result = Completer<void>();
    barriers.add(result);
    return result;
  }

  StreamController<List<int>> body({Future<void> Function()? onCancel}) {
    final result = StreamController<List<int>>(onCancel: onCancel);
    bodies.add(result);
    return result;
  }

  OfflineDownloadManager manager({
    bool executionPermitted = true,
    Future<http.StreamedResponse> Function(http.BaseRequest)? handle,
    Future<void> Function(List<MusicTrack>)? sync,
    Future<PlaybackSource> Function(MusicTrack, bool)? resolve,
  }) {
    final result = OfflineDownloadManager(
      directory: directory,
      accountId: () => account,
      sessionEpoch: () => epoch,
      executionPermitted: executionPermitted,
      resolveSource: (track, forceRefresh) async {
        resolutions.add(track.id);
        if (resolve != null) return resolve(track, forceRefresh);
        return PlaybackSource(
          trackId: track.id,
          uri: Uri.https('execution.invalid', '/${track.sourceId}'),
        );
      },
      clientFactory: () => MockClient.streaming((request, _) async {
        ranges.add(request.headers['range']);
        if (handle != null) return handle(request);
        return http.StreamedResponse(
          Stream.value(_audio),
          200,
          contentLength: _audio.length,
        );
      }),
      onCompletedTracksChanged: sync,
      networkTimeout: const Duration(seconds: 3),
    );
    managers.add(result);
    return result;
  }

  Future<Map<String, dynamic>> manifest() async => jsonDecode(
    await File(p.join(directory.path, 'manifest.json')).readAsString(),
  ) as Map<String, dynamic>;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('tuneberth-system-');
    managers = [];
    barriers = [];
    bodies = [];
    resolutions = [];
    ranges = [];
    account = 'account-a';
    epoch = 0;
  });

  tearDown(() async {
    for (final barrier in barriers) {
      if (!barrier.isCompleted) barrier.complete();
    }
    for (final stream in bodies) {
      unawaited(stream.close());
    }
    for (final downloader in managers.reversed) {
      await downloader.close();
    }
    await directory.delete(recursive: true);
  });

  test(
    'user resume and retry cannot bypass absent system permission',
    () async {
      final downloader = manager(executionPermitted: false);
      await downloader.enqueueBatch([_track('resume'), _track('cancel')]);
      final first = downloader.entryFor(_track('resume'))!;
      final second = downloader.entryFor(_track('cancel'))!;
      await downloader.pause(first.id);
      await downloader.resume(first.id);
      await downloader.cancel(second.id);
      await downloader.retry(second.id);
      await downloader.waitForIdle();
      expect(downloader.executionPermitted, isFalse);
      expect(resolutions, isEmpty);
      expect(ranges, isEmpty);
      expect(
        downloader.entries.every((entry) => entry.systemInterrupted),
        isTrue,
      );
      expect(downloader.entries.every((entry) => entry.isActive), isTrue);
      await downloader.resumeAfterSystem(
        accountId: 'account-a',
        sessionEpoch: 0,
      );
      await downloader.waitForIdle();
      expect(downloader.entries.every((entry) => entry.isComplete), isTrue);
      expect(
        downloader.entries.every((entry) => !entry.systemInterrupted),
        isTrue,
      );
      expect(resolutions.toSet(), {_track('resume').id, _track('cancel').id});
    },
  );

  test(
    'suspension drains actual cancellation and persists a resumable prefix',
    () async {
      final cancelled = gate();
      final release = gate();
      final stream = body(
        onCancel: () async {
          cancelled.complete();
          await release.future;
        },
      );
      final downloader = manager(
        handle: (_) async => http.StreamedResponse(
          stream.stream,
          200,
          contentLength: _audio.length,
        ),
      );
      await downloader.enqueue(_track('prefix'));
      await _until(() => ranges.isNotEmpty);
      stream.add(_audio.sublist(0, _prefixBytes));
      await _until(
        () => downloader.entries.single.receivedBytes == _prefixBytes,
      );
      var acknowledged = false;
      final suspending = downloader.suspendForSystem().then((_) {
        acknowledged = true;
      });
      expect(downloader.executionPermitted, isFalse);
      expect(downloader.entries.single.systemInterrupted, isTrue);
      await cancelled.future;
      expect(acknowledged, isFalse);
      release.complete();
      await suspending;
      final entry = downloader.entries.single;
      expect(entry.status, OfflineDownloadStatus.queued);
      expect(entry.receivedBytes, _prefixBytes);
      expect(await File('${entry.filePath}.part').length(), _prefixBytes);
      expect(
        ((await manifest())['entries'] as List).single['systemInterrupted'],
        isTrue,
      );
      expect(await downloader.resolveLocalSource(entry.localTrack), isNull);
      await downloader.close();

      final restored = manager(
        handle: (request) async {
          expect(request.headers['range'], 'bytes=$_prefixBytes-');
          return http.StreamedResponse(
            Stream.value(_audio.sublist(_prefixBytes)),
            206,
            contentLength: _audio.length - _prefixBytes,
            headers: {
              'content-range':
                  'bytes $_prefixBytes-${_audio.length - 1}/${_audio.length}',
            },
          );
        },
      );
      await restored.initialize();
      expect(restored.executionPermitted, isFalse);
      expect(restored.entries.single.systemInterrupted, isTrue);
      expect(ranges.length, 1);
      await restored.resumeAfterSystem(accountId: 'account-a', sessionEpoch: 0);
      await restored.waitForIdle();
      expect(restored.entries.single.isComplete, isTrue);
      expect(await File(entry.filePath).readAsBytes(), _audio);
      expect(ranges, [null, 'bytes=$_prefixBytes-']);
    },
  );

  test('cold system host restores unannounced running states and leaves terminal intents alone', () async {
    final writer = manager(executionPermitted: false);
    final names = [
      'queued',
      'downloading',
      'verifying',
      'paused',
      'cancelled',
      'failed',
    ];
    await writer.enqueueBatch(names.map(_track));
    await writer.close();
    final saved = await manifest();
    for (final raw in saved['entries'] as List) {
      raw['status'] = (raw['track'] as Map)['sourceId'];
      raw['intent'] = switch (raw['status']) {
        'paused' => 'paused',
        'cancelled' => 'cancelled',
        _ => 'running',
      };
      raw.remove('systemInterrupted');
    }
    await File(p.join(directory.path, 'manifest.json'))
        .writeAsString(jsonEncode(saved), flush: true);
    final restored = manager(executionPermitted: false);
    await restored.initialize();
    expect(resolutions, isEmpty);
    expect(
      restored.entries
          .take(3)
          .every(
            (entry) =>
                entry.systemInterrupted &&
                entry.status == OfflineDownloadStatus.queued,
          ),
      isTrue,
    );
    expect(restored.entryFor(_track('paused'))!.isPaused, isTrue);
    expect(
      restored.entryFor(_track('cancelled'))!.status,
      OfflineDownloadStatus.cancelled,
    );
    expect(
      restored.entryFor(_track('failed'))!.status,
      OfflineDownloadStatus.failed,
    );
    await restored.resumeAfterSystem(accountId: 'account-a', sessionEpoch: 0);
    await restored.waitForIdle();
    expect(restored.completedTracks.length, 3);
    expect(
      resolutions.toSet(),
      names.take(3).map((id) => _track(id).id).toSet(),
    );
    expect(restored.entryFor(_track('paused'))!.isPaused, isTrue);
    expect(
      restored.entryFor(_track('cancelled'))!.status,
      OfflineDownloadStatus.cancelled,
    );
  });

  test(
    'pause, cancel, logout and removal remain authoritative during suspension',
    () async {
      final downloader = manager(executionPermitted: false);
      await downloader.enqueueBatch(
        ['pause', 'cancel', 'remove', 'logout'].map(_track),
      );
      await downloader.suspendForSystem();
      await downloader.pause(downloader.entryFor(_track('pause'))!.id);
      await downloader.cancel(downloader.entryFor(_track('cancel'))!.id);
      await downloader.remove(downloader.entryFor(_track('remove'))!.id);
      final logoutId = downloader.entryFor(_track('logout'))!.id;
      downloader.cancelForSessionChange();
      epoch++;
      await downloader.waitForIdle();
      await expectLater(
        downloader.resumeAfterSystem(accountId: 'account-a', sessionEpoch: 0),
        throwsStateError,
      );
      await downloader.resumeAfterSystem(
        accountId: 'account-a',
        sessionEpoch: epoch,
      );
      await downloader.waitForIdle();
      expect(resolutions, isEmpty);
      expect(
        downloader.entries.every(
          (entry) => entry.status == OfflineDownloadStatus.cancelled,
        ),
        isTrue,
      );
      expect(
        downloader.entries.every((entry) => !entry.systemInterrupted),
        isTrue,
      );
      expect(downloader.entries.any((entry) => entry.id == logoutId), isTrue);
      expect(downloader.entryFor(_track('remove')), isNull);
    },
  );

  test(
    'stale account and session permits never start a queued writer',
    () async {
      final downloader = manager(executionPermitted: false);
      await downloader.enqueue(_track('stale'));
      await expectLater(
        downloader.resumeAfterSystem(
          accountId: 'other-account',
          sessionEpoch: 0,
        ),
        throwsStateError,
      );
      epoch++;
      await expectLater(
        downloader.resumeAfterSystem(accountId: 'account-a', sessionEpoch: 0),
        throwsStateError,
      );
      expect(resolutions, isEmpty);
      expect(downloader.executionPermitted, isFalse);
      account = 'other-account';
      await downloader.resumeAfterSystem(
        accountId: 'other-account',
        sessionEpoch: epoch,
      );
      await downloader.waitForIdle();
      expect(resolutions, isEmpty);
      expect(downloader.entries.single.status, OfflineDownloadStatus.cancelled);
      expect(downloader.entries.single.systemInterrupted, isFalse);
      await downloader.close();
      final restored = manager(executionPermitted: false);
      await restored.initialize();
      expect(restored.entries.single.status, OfflineDownloadStatus.cancelled);
      expect(restored.entries.single.systemInterrupted, isFalse);
      expect(resolutions, isEmpty);
    },
  );

  test('suspension during catalog publication retains verified bytes for gated repair', () async {
    final entered = gate();
    final release = gate();
    var block = true;
    final downloader = manager(
      sync: (tracks) async {
        if (tracks.isNotEmpty && block) {
          block = false;
          entered.complete();
          await release.future;
        }
      },
    );
    await downloader.enqueue(_track('catalog'));
    await entered.future;
    var acknowledged = false;
    final suspending = downloader.suspendForSystem().then(
      (_) => acknowledged = true,
    );
    expect(downloader.entries.single.systemInterrupted, isTrue);
    expect(downloader.completedTracks, isEmpty);
    expect(acknowledged, isFalse);
    release.complete();
    await suspending;
    expect(downloader.entries.single.status, OfflineDownloadStatus.queued);
    expect(
      downloader.entries.single.contentSha1,
      sha1.convert(_audio).toString(),
    );
    expect(
      await File(downloader.entries.single.filePath).readAsBytes(),
      _audio,
    );
    await downloader.resumeAfterSystem(accountId: 'account-a', sessionEpoch: 0);
    await downloader.waitForIdle();
    expect(downloader.entries.single.isComplete, isTrue);
    expect(resolutions.length, 1);
    expect(ranges.length, 1);
  });

  test(
    'a newer suspension invalidates a permit waiting for cancellation drain',
    () async {
      final cancelled = gate();
      final release = gate();
      final stream = body(
        onCancel: () async {
          cancelled.complete();
          await release.future;
        },
      );
      final downloader = manager(
        handle: (_) async => http.StreamedResponse(
          stream.stream,
          200,
          contentLength: _audio.length,
        ),
      );
      await downloader.enqueue(_track('generation'));
      await _until(() => ranges.isNotEmpty);
      stream.add(_audio.sublist(0, _prefixBytes));
      await _until(
        () => downloader.entries.single.receivedBytes == _prefixBytes,
      );
      final firstStop = downloader.suspendForSystem();
      final permit = downloader.resumeAfterSystem(
        accountId: 'account-a',
        sessionEpoch: 0,
      );
      final rejected = expectLater(permit, throwsStateError);
      await cancelled.future;
      final secondStop = downloader.suspendForSystem();
      release.complete();
      await Future.wait([firstStop, secondStop, rejected]);
      expect(downloader.executionPermitted, isFalse);
      expect(downloader.entries.single.systemInterrupted, isTrue);
      expect(resolutions.length, 1);
    },
  );

  test('a cold prepared transaction waits for permission and then repairs without HTTP', () async {
    final io = _PromotionOverrides();
    addTearDown(() {
      if (!io.release.isCompleted) io.release.complete();
    });
    await IOOverrides.runZoned(() async {
      final stream = body();
      final writer = manager(
        handle: (_) async => http.StreamedResponse(
          stream.stream,
          200,
          contentLength: _audio.length,
        ),
      );
      await writer.enqueue(_track('prepared'));
      await _until(() => ranges.isNotEmpty);
      stream.add(_audio.sublist(0, _prefixBytes));
      await _until(() => writer.entries.single.receivedBytes == _prefixBytes);
      io.armed = true;
      stream.add(_audio.sublist(_prefixBytes));
      unawaited(stream.close());
      await io.entered.future;
      // Capture the actual durable prepared journal at the unannounced death
      // boundary, before any system-suspension marker could have been written.
      final saved = await manifest();
      final raw = (saved['entries'] as List).single as Map;
      expect(raw['promotion'], isNotNull);
      expect(raw['systemInterrupted'], isNull);
      final stopping = writer.suspendForSystem();
      io.release.complete();
      await stopping;
      await writer.close();
      await File(p.join(directory.path, 'manifest.json'))
          .writeAsString(jsonEncode(saved), flush: true);

      final restored = manager(executionPermitted: false);
      await restored.initialize();
      expect(restored.entries.single.systemInterrupted, isTrue);
      expect(restored.completedTracks, isEmpty);
      expect(restored.entries.single.promotion, isNotNull);
      expect(ranges.length, 1);
      await restored.resumeAfterSystem(accountId: 'account-a', sessionEpoch: 0);
      await restored.waitForIdle();
      expect(restored.entries.single.isComplete, isTrue);
      expect(ranges.length, 1);
      expect(resolutions.length, 1);
      expect(
        await File(restored.entries.single.filePath).readAsBytes(),
        _audio,
      );
    }, createFile: io.createFile);
  });

  test('a stop while the permit write is pending revokes execution before any HTTP', () async {
    final io = _ManifestOverrides();
    addTearDown(() {
      if (!io.release.isCompleted) io.release.complete();
    });
    await IOOverrides.runZoned(() async {
      final downloader = manager(executionPermitted: false);
      await downloader.enqueue(_track('permit-write'));
      io.armed = true;
      final permit = downloader.resumeAfterSystem(
        accountId: 'account-a',
        sessionEpoch: 0,
      );
      final rejected = expectLater(permit, throwsStateError);
      await io.entered.future;
      final stopping = downloader.suspendForSystem();
      io.release.complete();
      await Future.wait([stopping, rejected]);
      expect(resolutions, isEmpty);
      expect(downloader.executionPermitted, isFalse);
      expect(downloader.entries.single.systemInterrupted, isTrue);
      expect(
        ((await manifest())['entries'] as List).single['systemInterrupted'],
        isTrue,
      );
    }, createFile: io.createFile);
  });

  test('close during a system drain preserves running intent and releases its owner', () async {
    final cancelled = gate();
    final release = gate();
    final stream = body(
      onCancel: () async {
        cancelled.complete();
        await release.future;
      },
    );
    final downloader = manager(
      handle: (_) async => http.StreamedResponse(
        stream.stream,
        200,
        contentLength: _audio.length,
      ),
    );
    await downloader.enqueue(_track('close'));
    await _until(() => ranges.isNotEmpty);
    stream.add(_audio.sublist(0, _prefixBytes));
    await _until(() => downloader.entries.single.receivedBytes == _prefixBytes);
    final stopping = downloader.suspendForSystem();
    await cancelled.future;
    final closing = downloader.close();
    release.complete();
    await Future.wait([stopping, closing]);
    final restored = manager(executionPermitted: false);
    await restored.initialize();
    expect(restored.entries.single.status, OfflineDownloadStatus.queued);
    expect(restored.entries.single.systemInterrupted, isTrue);
    expect(restored.entries.single.receivedBytes, _prefixBytes);
    expect(ranges.length, 1);
  });

  test(
    'bulk repair accepted across a system stop remains a durable queued intent',
    () async {
      final io = _ManifestOverrides();
      addTearDown(() {
        if (!io.release.isCompleted) io.release.complete();
      });
      await IOOverrides.runZoned(() async {
        var rejectCatalog = true;
        final downloader = manager(
          sync: (tracks) async {
            if (tracks.isNotEmpty && rejectCatalog) throw StateError('fixture');
          },
        );
        await downloader.enqueue(_track('bulk-repair'));
        await downloader.waitForIdle();
        expect(downloader.entries.single.status, OfflineDownloadStatus.failed);
        rejectCatalog = false;
        io.armed = true;
        final admitting = downloader.enqueueBatch([_track('bulk-repair')]);
        await io.entered.future;
        final stopping = downloader.suspendForSystem();
        io.release.complete();
        final result = await admitting;
        await stopping;
        expect(result.accepted, 1);
        expect(result.failed, 0);
        expect(downloader.entries.single.systemInterrupted, isTrue);
        expect(downloader.completedTracks, isEmpty);
        expect(
          ((await manifest())['entries'] as List).single['systemInterrupted'],
          isTrue,
        );
        await downloader.resumeAfterSystem(
          accountId: 'account-a',
          sessionEpoch: 0,
        );
        await downloader.waitForIdle();
        expect(downloader.entries.single.isComplete, isTrue);
        expect(ranges.length, 1);
      }, createFile: io.createFile);
    },
  );

  test(
    'an execution grant does not authorize a later account session',
    () async {
      final downloader = manager(executionPermitted: false);
      await downloader.resumeAfterSystem(
        accountId: 'account-a',
        sessionEpoch: 0,
      );
      expect(downloader.executionPermitted, isTrue);
      epoch++;
      expect(downloader.executionPermitted, isFalse);
      await downloader.enqueue(_track('new-session'));
      await downloader.waitForIdle();
      expect(resolutions, isEmpty);
      expect(downloader.entries.single.systemInterrupted, isTrue);
      await downloader.resumeAfterSystem(
        accountId: 'account-a',
        sessionEpoch: epoch,
      );
      await downloader.waitForIdle();
      expect(downloader.entries.single.isComplete, isTrue);
      expect(resolutions.length, 1);
    },
  );

  for (final intent in ['pause', 'cancel']) {
    test(
      'system stop cannot replace $intent during a pending catalog publication',
      () async {
        final entered = gate();
        final release = gate();
        var blocked = true;
        final downloader = manager(
          sync: (tracks) async {
            if (tracks.isNotEmpty && blocked) {
              blocked = false;
              entered.complete();
              await release.future;
            }
          },
        );
        await downloader.enqueue(_track('pending-$intent'));
        await entered.future;
        final id = downloader.entries.single.id;
        final userChange = intent == 'pause'
            ? downloader.pause(id)
            : downloader.cancel(id);
        await _until(
          () => intent == 'pause'
              ? downloader.entries.single.isPaused
              : downloader.entries.single.status ==
                    OfflineDownloadStatus.cancelled,
        );
        final stopping = downloader.suspendForSystem();
        final secondStop = downloader.suspendForSystem();
        expect(downloader.entries.single.systemInterrupted, isFalse);
        release.complete();
        await Future.wait([userChange, stopping, secondStop]);
        await downloader.close();
        final restored = manager(executionPermitted: false);
        await restored.initialize();
        final expected = intent == 'pause'
            ? OfflineDownloadStatus.paused
            : OfflineDownloadStatus.cancelled;
        expect(restored.entries.single.status, expected);
        expect(restored.entries.single.systemInterrupted, isFalse);
        await restored.resumeAfterSystem(
          accountId: 'account-a',
          sessionEpoch: 0,
        );
        await restored.waitForIdle();
        expect(restored.entries.single.status, expected);
        expect(resolutions.length, 1);
      },
    );
  }

  test(
    'system suspension drains only the previous source resolution generation',
    () async {
      final pending = Completer<PlaybackSource>();
      final track = _track('resolve-drain');
      final source = PlaybackSource(
        trackId: track.id,
        uri: Uri.https('execution.invalid', '/resolve'),
      );
      addTearDown(() {
        if (!pending.isCompleted) pending.complete(source);
      });
      final downloader = manager(resolve: (_, _) => pending.future);
      await downloader.enqueue(track);
      await _until(() => resolutions.length == 1);
      var acknowledged = false;
      final stopping = downloader.suspendForSystem().then(
        (_) => acknowledged = true,
      );
      await downloader.cancel(downloader.entries.single.id);
      expect(acknowledged, isFalse);
      expect(ranges, isEmpty);
      pending.complete(source);
      await stopping;
      expect(downloader.entries.single.status, OfflineDownloadStatus.cancelled);
      expect(ranges, isEmpty);
      await downloader.resumeAfterSystem(
        accountId: 'account-a',
        sessionEpoch: 0,
      );
      await downloader.enqueue(_track('later-generation'));
      await downloader.waitForIdle();
      expect(resolutions.length, 2);
      expect(ranges.length, 1);
      expect(downloader.entries.where((entry) => entry.isComplete).length, 1);
    },
  );
}
