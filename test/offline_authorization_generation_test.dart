import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/offline/data/offline_download_manager.dart';
import 'package:tuneberth/features/offline/domain/offline_download.dart';
import 'package:tuneberth/features/playback/domain/playback_source.dart';

final _audio = List<int>.generate(32768, (index) => (index * 19) % 251);
final _digest = sha1.convert(_audio).toString();
const _prefixBytes = 4096;

MusicTrack _track(String name) => MusicTrack(
  id: '115:$name',
  sourceId: name,
  sourceType: MusicSourceType.cloud115,
  title: 'Durable authorization $name',
  extension: 'flac',
  fileSize: _audio.length,
  sha1: _digest,
  modifiedAt: 123,
);

Future<void> _until(bool Function() condition) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('Authorization test did not reach its gate');
    }
    await Future<void>.delayed(const Duration(milliseconds: 2));
  }
}

/// Gates real manifest writes and prepared-body reads, rather than replacing
/// the manager's queue, persistence or publication implementation.
final class _DiskOverrides extends IOOverrides {
  Future<void> Function(String)? beforeManifestWrite;
  Future<void> Function()? beforeBodyRead;
  void Function()? afterBodyClose;
  String? observedBody;

  @override
  File createFile(String path) {
    final file = super.createFile(path);
    return p.basename(path) == 'manifest.json.tmp' || path == observedBody
        ? _ObservedFile(file, this)
        : file;
  }
}

final class _ObservedFile implements File {
  _ObservedFile(this.file, this.observer);
  final File file;
  final _DiskOverrides observer;

  @override
  String get path => file.path;
  @override
  Future<bool> exists() => file.exists();
  @override
  Future<int> length() => file.length();
  @override
  Future<Uint8List> readAsBytes() => file.readAsBytes();
  @override
  Future<File> rename(String newPath) => file.rename(newPath);
  @override
  Future<FileSystemEntity> delete({bool recursive = false}) =>
      file.delete(recursive: recursive);
  @override
  Stream<List<int>> openRead([int? start, int? end]) =>
      file.openRead(start, end);

  @override
  Future<RandomAccessFile> open({FileMode mode = FileMode.read}) async {
    final reader = await file.open(mode: mode);
    return path == observer.observedBody &&
            (observer.beforeBodyRead != null || observer.afterBodyClose != null)
        ? _ObservedReader(reader, observer)
        : reader;
  }

  @override
  Future<File> writeAsString(
    String contents, {
    FileMode mode = FileMode.write,
    Encoding encoding = utf8,
    bool flush = false,
  }) async {
    if (p.basename(path) == 'manifest.json.tmp') {
      await observer.beforeManifestWrite?.call(contents);
    }
    return file.writeAsString(
      contents,
      mode: mode,
      encoding: encoding,
      flush: flush,
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _ObservedReader implements RandomAccessFile {
  _ObservedReader(this.reader, this.observer);
  final RandomAccessFile reader;
  final _DiskOverrides observer;

  @override
  Future<int> readInto(List<int> buffer, [int start = 0, int? end]) async {
    await observer.beforeBodyRead?.call();
    return reader.readInto(buffer, start, end);
  }

  @override
  Future<void> close() async {
    await reader.close();
    observer.afterBodyClose?.call();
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
  int? generation = 11;

  Completer<void> gate() {
    final result = Completer<void>();
    barriers.add(result);
    return result;
  }

  StreamController<List<int>> body() {
    final result = StreamController<List<int>>();
    bodies.add(result);
    return result;
  }

  OfflineDownloadManager manager({
    bool executionPermitted = true,
    bool durable = true,
    Future<PlaybackSource> Function(MusicTrack, bool)? resolve,
    Future<http.StreamedResponse> Function(http.BaseRequest)? handle,
    Future<void> Function(List<MusicTrack>)? sync,
  }) {
    final result = OfflineDownloadManager(
      directory: directory,
      accountId: () => account,
      sessionEpoch: () => epoch,
      authorizationGeneration: durable ? () => generation : null,
      executionPermitted: executionPermitted,
      resolveSource: (track, forceRefresh) async {
        resolutions.add(track.id);
        if (resolve != null) return resolve(track, forceRefresh);
        return PlaybackSource(
          trackId: track.id,
          uri: Uri.https('authorization.invalid', '/${track.sourceId}'),
        );
      },
      clientFactory: () => MockClient.streaming((request, _) async {
        final range = request.headers['range'];
        ranges.add(range);
        if (handle != null) return handle(request);
        final start = range == null
            ? 0
            : int.parse(RegExp(r'^bytes=(\d+)-$').firstMatch(range)![1]!);
        return http.StreamedResponse(
          Stream.value(_audio.sublist(start)),
          range == null ? 200 : 206,
          contentLength: _audio.length - start,
          headers: {
            if (range != null)
              'content-range':
                  'bytes $start-${_audio.length - 1}/${_audio.length}',
          },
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

  Future<Map<String, dynamic>> savedRow() async =>
      Map<String, dynamic>.from(((await manifest())['entries'] as List).single);

  Future<void> changeRow(void Function(Map<String, dynamic>) change) async {
    final saved = await manifest();
    final row = Map<String, dynamic>.from((saved['entries'] as List).single);
    change(row);
    saved['entries'] = [row];
    await File(p.join(directory.path, 'manifest.json'))
        .writeAsString(jsonEncode(saved), flush: true);
  }

  Future<OfflineDownload> seedQueued(
    String name, {
    bool prefix = false,
    bool durable = true,
  }) async {
    final writer = manager(executionPermitted: false, durable: durable);
    await writer.enqueue(_track(name));
    final entry = writer.entries.single;
    await writer.close();
    if (prefix) {
      final bytes = _audio.sublist(0, _prefixBytes);
      await File('${entry.filePath}.part').writeAsBytes(bytes, flush: true);
      await File('${entry.filePath}.part.resume.json').writeAsString(
        jsonEncode({
          'version': 1,
          'id': entry.id,
          'received': bytes.length,
          'total': _audio.length,
          'validator': null,
          'blocks': [],
          'tail': sha256.convert(bytes).toString(),
        }),
        flush: true,
      );
    }
    return entry;
  }

  Future<OfflineDownload> seedRepair({
    required String name,
    bool prepared = true,
    bool partial = false,
    bool durable = true,
    String status = 'failed',
  }) async {
    final entry = await seedQueued(name, durable: durable);
    await changeRow((row) {
      row['status'] = status;
      row.remove('systemInterrupted');
      row['received'] = _audio.length;
      row['sha1'] = prepared ? '' : _digest;
      if (prepared) {
        row['promotion'] = {
          'version': 1,
          'attempt': 'a' * 32,
          'size': _audio.length,
          'sha1': _digest,
        };
      }
    });
    await File('${entry.filePath}${partial ? '.part' : ''}')
        .writeAsBytes(_audio, flush: true);
    return entry;
  }

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('tuneberth-authority-');
    managers = [];
    barriers = [];
    bodies = [];
    resolutions = [];
    ranges = [];
    account = 'account-a';
    epoch = 0;
    generation = 11;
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
    'same-account cold epoch reset cannot revive an older durable generation',
    () async {
      epoch = 41;
      final original = await seedQueued('old-generation', prefix: true);
      final checkpoint = await File('${original.filePath}.part.resume.json')
          .readAsString();
      epoch = 0;
      generation = 12;
      final restored = manager(executionPermitted: false);
      await restored.initialize();
      await restored.resumeAfterSystem(
        accountId: 'account-a',
        sessionEpoch: 0,
        authorizationGeneration: 12,
      );
      await restored.waitForIdle();
      final blocked = restored.entries.single;
      expect(blocked.status, OfflineDownloadStatus.cancelled);
      expect(blocked.authorizationGeneration, 11);
      expect(blocked.receivedBytes, _prefixBytes);
      expect(resolutions, isEmpty);
      expect(ranges, isEmpty);
      expect(restored.completedTracks, isEmpty);
      expect(await restored.resolveLocalSource(original.localTrack), isNull);
      expect(
        await File('${blocked.filePath}.part').readAsBytes(),
        _audio.sublist(0, _prefixBytes),
      );
      expect(
        await File('${blocked.filePath}.part.resume.json').readAsString(),
        checkpoint,
      );
      expect((await savedRow())['authorizationGeneration'], 11);
    },
  );

  test(
    'same durable generation resumes a real prefix across cold epoch reset',
    () async {
      epoch = 41;
      final original = await seedQueued('same-generation', prefix: true);
      epoch = 0;
      final restored = manager(executionPermitted: false);
      await restored.initialize();
      expect(resolutions, isEmpty);
      await restored.resumeAfterSystem(
        accountId: 'account-a',
        sessionEpoch: 0,
        authorizationGeneration: 11,
      );
      await restored.waitForIdle();
      final completed = restored.entries.single;
      expect(completed.isComplete, isTrue);
      expect(completed.authorizationGeneration, 11);
      expect(completed.id, original.id);
      expect(completed.filePath, original.filePath);
      expect(ranges, ['bytes=$_prefixBytes-']);
      expect(await File(completed.filePath).readAsBytes(), _audio);
    },
  );

  for (final invalid in <int?>[null, 0, -1, 9007199254740992]) {
    test(
      'a supplied generation callback returning $invalid blocks admission and permits',
      () async {
        generation = invalid;
        final downloader = manager(executionPermitted: false);
        await expectLater(
          downloader.enqueue(_track('invalid-single')),
          throwsStateError,
        );
        final batch = await downloader.enqueueBatch([_track('invalid-batch')]);
        expect(batch.accepted, 0);
        expect(batch.failed, 1);
        await expectLater(
          downloader.resumeAfterSystem(
            accountId: 'account-a',
            sessionEpoch: 0,
            authorizationGeneration: invalid,
          ),
          throwsStateError,
        );
        expect(downloader.entries, isEmpty);
        expect(downloader.executionPermitted, isFalse);
        expect(resolutions, isEmpty);
        expect(ranges, isEmpty);
      },
    );
  }

  test('durable permits require an explicit matching generation', () async {
    await seedQueued('permit-generation');
    final restored = manager(executionPermitted: false);
    await restored.initialize();
    for (final supplied in <int?>[null, 0, 10, 12]) {
      await expectLater(
        restored.resumeAfterSystem(
          accountId: 'account-a',
          sessionEpoch: 0,
          authorizationGeneration: supplied,
        ),
        throwsStateError,
      );
    }
    expect(restored.executionPermitted, isFalse);
    expect(resolutions, isEmpty);
    expect(ranges, isEmpty);
    await restored.resumeAfterSystem(
      accountId: 'account-a',
      sessionEpoch: 0,
      authorizationGeneration: 11,
    );
    await restored.waitForIdle();
    expect(restored.entries.single.isComplete, isTrue);
  });

  test('omitting the callback retains non-durable desktop execution', () async {
    generation = null;
    final downloader = manager(durable: false);
    await downloader.enqueue(_track('desktop'));
    await downloader.waitForIdle();
    expect(downloader.entries.single.isComplete, isTrue);
    expect(downloader.entries.single.authorizationGeneration, isNull);
    expect((await savedRow()).containsKey('authorizationGeneration'), isFalse);
    expect(ranges, [null]);
  });

  for (final action in ['retry', 'resume', 'batch']) {
    test(
      'legacy records need explicit $action to persist the current generation',
      () async {
        final original = await seedQueued('legacy-$action', prefix: true);
        await changeRow((row) => row.remove('authorizationGeneration'));
        final restored = manager(executionPermitted: false);
        await restored.initialize();
        await restored.resumeAfterSystem(
          accountId: 'account-a',
          sessionEpoch: 0,
          authorizationGeneration: 11,
        );
        await restored.waitForIdle();
        expect(restored.entries.single.status, OfflineDownloadStatus.cancelled);
        expect(restored.entries.single.authorizationGeneration, isNull);
        expect(
          (await savedRow()).containsKey('authorizationGeneration'),
          isFalse,
        );
        expect(ranges, isEmpty);
        if (action == 'retry') await restored.retry(original.id);
        if (action == 'resume') {
          await restored.pause(original.id);
          await restored.resume(original.id);
        }
        if (action == 'batch') {
          final result = await restored.enqueueBatch([
            _track('legacy-$action'),
          ]);
          expect(result.accepted, 1);
          expect(result.failed, 0);
        }
        await restored.waitForIdle();
        expect(restored.entries.single.isComplete, isTrue);
        expect(restored.entries.single.authorizationGeneration, 11);
        expect(restored.entries.single.id, original.id);
        expect(restored.entries.single.filePath, original.filePath);
        expect((await savedRow())['authorizationGeneration'], 11);
        expect(ranges, ['bytes=$_prefixBytes-']);
      },
    );
  }

  for (final batch in [false, true]) {
    test(
      '${batch ? 'batch' : 'single'} admission rechecks generation after its durable write',
      () async {
        final observer = _DiskOverrides();
        final entered = gate();
        final release = gate();
        await IOOverrides.runWithIOOverrides(() async {
          final downloader = manager();
          await downloader.initialize();
          observer.beforeManifestWrite = (payload) async {
            if (entered.isCompleted) return;
            final rows = (jsonDecode(payload) as Map)['entries'] as List;
            if (rows.isEmpty) return;
            expect((rows.single as Map)['authorizationGeneration'], 11);
            entered.complete();
            await release.future;
          };
          final Future<void> admission;
          if (batch) {
            admission = downloader
                .enqueueBatch([_track('manifest-batch')])
                .then((result) {
                  expect(result.accepted, 0);
                  expect(result.failed, 1);
                });
          } else {
            admission = expectLater(
              downloader.enqueue(_track('manifest-single')),
              throwsStateError,
            );
          }
          await entered.future;
          generation = 12;
          release.complete();
          await admission;
          await downloader.waitForIdle();
          expect(resolutions, isEmpty);
          expect(ranges, isEmpty);
          expect(
            downloader.entries.single.status,
            OfflineDownloadStatus.cancelled,
          );
          expect(downloader.entries.single.authorizationGeneration, 11);
          expect((await savedRow())['status'], 'cancelled');
          expect((await savedRow())['authorizationGeneration'], 11);
        }, observer);
      },
    );
  }

  for (final stage in ['resolver', 'response', 'body']) {
    test(
      'generation change at a late $stage cannot complete or publish',
      () async {
        final entered = gate();
        final release = gate();
        final stream = body();
        List<MusicTrack> catalog = [];
        final downloader = manager(
          resolve: (track, _) async {
            if (stage == 'resolver') {
              entered.complete();
              await release.future;
            }
            return PlaybackSource(
              trackId: track.id,
              uri: Uri.https('authorization.invalid', '/late'),
            );
          },
          handle: (_) async {
            if (stage == 'response') {
              entered.complete();
              await release.future;
            }
            return http.StreamedResponse(
              stage == 'body' ? stream.stream : Stream.value(_audio),
              200,
              contentLength: _audio.length,
            );
          },
          sync: (tracks) async => catalog = tracks,
        );
        await downloader.enqueue(_track('late-$stage'));
        if (stage == 'body') {
          await _until(() => ranges.isNotEmpty);
          stream.add(_audio.sublist(0, _prefixBytes));
          await _until(
            () => downloader.entries.single.receivedBytes == _prefixBytes,
          );
        } else {
          await entered.future;
        }
        generation = 12;
        release.complete();
        if (stage == 'body') {
          stream.add(_audio.sublist(_prefixBytes));
          unawaited(stream.close());
        }
        await downloader.waitForIdle();
        expect(
          downloader.entries.single.status,
          OfflineDownloadStatus.cancelled,
        );
        expect(downloader.entries.single.authorizationGeneration, 11);
        expect(downloader.completedTracks, isEmpty);
        expect(catalog, isEmpty);
        expect(
          await File(downloader.entries.single.filePath).exists(),
          isFalse,
        );
        expect((await savedRow())['status'], 'cancelled');
        if (stage == 'resolver') expect(ranges, isEmpty);
      },
    );
  }

  test(
    'old-generation prepared partial stays recoverable until explicit retry',
    () async {
      final original = await seedRepair(
        name: 'old-prepared',
        partial: true,
        status: 'verifying',
      );
      generation = 12;
      final downloader = manager(executionPermitted: false);
      await downloader.initialize();
      await downloader.resumeAfterSystem(
        accountId: 'account-a',
        sessionEpoch: 0,
        authorizationGeneration: 12,
      );
      await downloader.waitForIdle();
      expect(downloader.entries.single.status, OfflineDownloadStatus.cancelled);
      expect(downloader.entries.single.promotion, isNotNull);
      expect(await downloader.resolveLocalSource(original.localTrack), isNull);
      expect(await File('${original.filePath}.part').readAsBytes(), _audio);
      expect(resolutions, isEmpty);
      expect(ranges, isEmpty);
      await downloader.retry(original.id);
      await downloader.waitForIdle();
      expect(downloader.entries.single.isComplete, isTrue);
      expect(downloader.entries.single.authorizationGeneration, 12);
      expect(downloader.entries.single.id, original.id);
      expect(downloader.entries.single.filePath, original.filePath);
      expect((await savedRow())['authorizationGeneration'], 12);
      expect(resolutions, isEmpty);
      expect(ranges, isEmpty);
      expect(await File(original.filePath).readAsBytes(), _audio);
    },
  );

  for (final partial in [false, true]) {
    test(
      'generation change during prepared ${partial ? 'partial' : 'final'} hashing prevents recovery publication',
      () async {
        final original = await seedRepair(
          name: 'prepared-hash',
          partial: partial,
        );
        final entered = gate();
        final release = gate();
        final observer = _DiskOverrides()
          ..observedBody = '${original.filePath}${partial ? '.part' : ''}';
        await IOOverrides.runWithIOOverrides(() async {
          final downloader = manager();
          await downloader.initialize();
          observer.beforeBodyRead = () async {
            if (entered.isCompleted) return;
            entered.complete();
            await release.future;
          };
          final retrying = downloader.retry(original.id);
          await entered.future;
          generation = 12;
          release.complete();
          await retrying;
          await downloader.waitForIdle();
          expect(
            downloader.entries.single.status,
            OfflineDownloadStatus.cancelled,
          );
          expect(downloader.completedTracks, isEmpty);
          expect(
            await downloader.resolveLocalSource(original.localTrack),
            isNull,
          );
          expect(resolutions, isEmpty);
          expect(ranges, isEmpty);
          expect(downloader.entries.single.authorizationGeneration, 11);
        }, observer);
      },
    );
  }

  for (final prepared in [false, true]) {
    for (final stage in ['manifest', 'catalog']) {
      test(
        '${prepared ? 'prepared' : 'verified copy-only'} repair fences generation changes during $stage publication',
        () async {
          final original = await seedRepair(
            name: 'repair-publish',
            prepared: prepared,
          );
          final entered = gate();
          final release = gate();
          final observer = _DiskOverrides();
          List<MusicTrack> catalog = [];
          var catalogArmed = false;
          await IOOverrides.runWithIOOverrides(() async {
            final downloader = manager(
              sync: (tracks) async {
                catalog = tracks;
                if (catalogArmed &&
                    stage == 'catalog' &&
                    tracks.isNotEmpty &&
                    !entered.isCompleted) {
                  entered.complete();
                  await release.future;
                }
              },
            );
            await downloader.initialize();
            catalogArmed = true;
            observer.beforeManifestWrite = (payload) async {
              if (stage != 'manifest' || entered.isCompleted) return;
              final rows = (jsonDecode(payload) as Map)['entries'] as List;
              if ((rows.single as Map)['status'] != 'completed') return;
              entered.complete();
              await release.future;
            };
            final retrying = downloader.retry(original.id);
            await entered.future;
            expect(downloader.completedTracks, isEmpty);
            expect(
              await downloader.resolveLocalSource(original.localTrack),
              isNull,
            );
            generation = 12;
            release.complete();
            await retrying;
            await downloader.waitForIdle();
            expect(
              downloader.entries.single.status,
              OfflineDownloadStatus.cancelled,
            );
            expect(downloader.entries.single.authorizationGeneration, 11);
            expect(downloader.completedTracks, isEmpty);
            expect(
              await downloader.resolveLocalSource(original.localTrack),
              isNull,
            );
            // Verified repair placeholders preserve favorites/history. They
            // remain non-playable because no completed entry was published.
            expect(catalog.single.id, 'offline:${original.id}');
            expect(catalog.single.sha1, _digest);
            expect(resolutions, isEmpty);
            expect(ranges, isEmpty);
            expect((await savedRow())['status'], 'cancelled');
            expect((await savedRow())['authorizationGeneration'], 11);
          }, observer);
        },
      );
    }
  }

  for (final stage in ['completion queue', 'catalog']) {
    test(
      'desktop device repair at $stage never becomes resumable download intent on system stop',
      () async {
        final original = await seedRepair(
          name: 'desktop-local-repair',
          prepared: false,
          durable: false,
        );
        final observer = _DiskOverrides()..observedBody = original.filePath;
        final entered = gate();
        final release = gate();
        final readClosed = gate();
        var armed = false;
        await IOOverrides.runWithIOOverrides(() async {
          final downloader = manager(
            durable: false,
            sync: (tracks) async {
              if (stage == 'catalog' &&
                  armed &&
                  tracks.isNotEmpty &&
                  !entered.isCompleted) {
                entered.complete();
                await release.future;
              }
            },
          );
          await downloader.initialize();
          expect(
            downloader.entries.single.status,
            OfflineDownloadStatus.failed,
          );
          expect(downloader.entries.single.authorizationGeneration, isNull);
          armed = true;
          if (stage == 'completion queue') {
            // A real foreground download owns the completion queue while its
            // final manifest write is blocked. The logged-out local repair
            // must wait behind it before _publishComplete gets to run.
            observer.beforeManifestWrite = (payload) async {
              if (entered.isCompleted) return;
              final rows = (jsonDecode(payload) as Map)['entries'] as List;
              final completingBlocker = rows.any(
                (raw) =>
                    (raw as Map)['id'] != original.id &&
                    raw['status'] == 'completed',
              );
              if (!completingBlocker) return;
              entered.complete();
              await release.future;
            };
            await downloader.enqueue(_track('completion-blocker'));
            await entered.future;
          }
          account = null;
          generation = null;
          epoch++;
          downloader.cancelForSessionChange();
          observer.afterBodyClose = () {
            if (!readClosed.isCompleted) readClosed.complete();
          };
          var retrySettled = false;
          final retrying = downloader
              .retry(original.id)
              .then((_) => retrySettled = true);
          if (stage == 'completion queue') {
            await readClosed.future;
            // Flush the completed reader's continuation so the real repair
            // has joined the occupied completion queue before the stop.
            await Future<void>.delayed(Duration.zero);
            expect(retrySettled, isFalse);
          } else {
            await entered.future;
          }
          final resolveCount = resolutions.length;
          final requestCount = ranges.length;
          final stopping = downloader.suspendForSystem();
          release.complete();
          await Future.wait([retrying, stopping]);
          await downloader.waitForIdle();
          final repaired = downloader.entries.singleWhere(
            (entry) => entry.id == original.id,
          );
          expect(repaired.status, OfflineDownloadStatus.failed);
          expect(repaired.isActive, isFalse);
          expect(repaired.systemInterrupted, isFalse);
          expect(repaired.authorizationGeneration, isNull);
          expect(downloader.completedTracks, isEmpty);
          final rows = (await manifest())['entries'] as List;
          final saved = rows.singleWhere(
            (raw) => (raw as Map)['id'] == original.id,
          ) as Map;
          expect(saved['status'], 'failed');
          expect(saved['systemInterrupted'], isNot(true));
          await File(original.filePath).delete();
          account = 'account-a';
          epoch++;
          await downloader.resumeAfterSystem(
            accountId: 'account-a',
            sessionEpoch: epoch,
          );
          await downloader.waitForIdle();
          final afterPermit = downloader.entries.singleWhere(
            (entry) => entry.id == original.id,
          );
          expect(afterPermit.status, OfflineDownloadStatus.failed);
          expect(afterPermit.isActive, isFalse);
          expect(afterPermit.systemInterrupted, isFalse);
          expect(resolutions.length, resolveCount);
          expect(ranges.length, requestCount);
          expect(await File(original.filePath).exists(), isFalse);
          expect(downloader.completedTracks, isEmpty);
        }, observer);
      },
    );
  }

  for (final stage in ['hash', 'completion queue']) {
    test(
      'desktop device repair cancel during $stage cannot revive the failed copy',
      () async {
        final original = await seedRepair(
          name: 'desktop-cancel-repair',
          prepared: false,
          durable: false,
        );
        final observer = _DiskOverrides()..observedBody = original.filePath;
        final entered = gate();
        final release = gate();
        final readClosed = gate();
        await IOOverrides.runWithIOOverrides(() async {
          final downloader = manager(durable: false);
          await downloader.initialize();
          if (stage == 'completion queue') {
            observer.beforeManifestWrite = (payload) async {
              if (entered.isCompleted) return;
              final rows = (jsonDecode(payload) as Map)['entries'] as List;
              if (!rows.any(
                (raw) =>
                    (raw as Map)['id'] != original.id &&
                    raw['status'] == 'completed',
              )) {
                return;
              }
              entered.complete();
              await release.future;
            };
            await downloader.enqueue(_track('cancel-completion-blocker'));
            await entered.future;
          }
          account = null;
          generation = null;
          epoch++;
          downloader.cancelForSessionChange();
          if (stage == 'hash') {
            observer.beforeBodyRead = () async {
              if (entered.isCompleted) return;
              entered.complete();
              await release.future;
            };
          } else {
            observer.afterBodyClose = () {
              if (!readClosed.isCompleted) readClosed.complete();
            };
          }
          var retrySettled = false;
          final retrying = downloader
              .retry(original.id)
              .then((_) => retrySettled = true);
          if (stage == 'hash') {
            await entered.future;
          } else {
            await readClosed.future;
            await Future<void>.delayed(Duration.zero);
          }
          expect(retrySettled, isFalse);
          final resolveCount = resolutions.length;
          final requestCount = ranges.length;
          final cancelling = downloader.cancel(original.id);
          await _until(
            () => downloader.entries.any(
              (entry) =>
                  entry.id == original.id &&
                  entry.status == OfflineDownloadStatus.cancelled,
            ),
          );
          expect(downloader.completedTracks, isEmpty);
          expect(await File(original.filePath).exists(), isTrue);
          release.complete();
          await Future.wait([retrying, cancelling]);
          await downloader.waitForIdle();
          final cancelled = downloader.entries.singleWhere(
            (entry) => entry.id == original.id,
          );
          expect(cancelled.status, OfflineDownloadStatus.cancelled);
          expect(cancelled.isActive, isFalse);
          expect(cancelled.systemInterrupted, isFalse);
          expect(downloader.completedTracks, isEmpty);
          expect(await File(original.filePath).readAsBytes(), _audio);
          expect(resolutions.length, resolveCount);
          expect(ranges.length, requestCount);
          final rows = (await manifest())['entries'] as List;
          expect(
            (rows.singleWhere((raw) => (raw as Map)['id'] == original.id)
                as Map)['status'],
            'cancelled',
          );
        }, observer);
      },
    );
  }

  for (final command in ['cancel', 'cancelForSessionChange']) {
    test(
      'desktop device repair $command before queued retry starts prevents hashing and revival',
      () async {
        final original = await seedRepair(
          name: 'desktop-queued-cancel',
          prepared: false,
          durable: false,
        );
        final observer = _DiskOverrides()..observedBody = original.filePath;
        final entered = gate();
        final release = gate();
        var hashReads = 0;
        await IOOverrides.runWithIOOverrides(() async {
          final downloader = manager(durable: false);
          await downloader.initialize();
          account = null;
          generation = null;
          epoch++;
          downloader.cancelForSessionChange();
          observer.beforeBodyRead = () async => hashReads++;
          // A real storage preference transaction occupies admission before
          // retry is requested. Cancellation must revoke the queued command.
          final admission = downloader.setStorageQuotaBytes(
            _audio.length * 3,
            persist: (_) async {
              entered.complete();
              await release.future;
            },
          );
          await entered.future;
          final retrying = downloader.retry(original.id);
          final Future<void> cancelling;
          if (command == 'cancel') {
            cancelling = downloader.cancel(original.id);
          } else {
            // Keep account, epoch and durable state unchanged. Explicit session
            // revocation must invalidate the command waiting for admission.
            downloader.cancelForSessionChange();
            cancelling = Future<void>.value();
          }
          await _until(
            () =>
                downloader.entries.single.status ==
                OfflineDownloadStatus.cancelled,
          );
          expect(hashReads, 0);
          release.complete();
          await Future.wait([admission, retrying, cancelling]);
          await downloader.waitForIdle();
          expect(
            downloader.entries.single.status,
            OfflineDownloadStatus.cancelled,
          );
          expect(downloader.entries.single.isActive, isFalse);
          expect(downloader.entries.single.systemInterrupted, isFalse);
          expect(downloader.completedTracks, isEmpty);
          expect(hashReads, 0);
          expect(resolutions, isEmpty);
          expect(ranges, isEmpty);
          expect(await File(original.filePath).readAsBytes(), _audio);
          expect((await savedRow())['status'], 'cancelled');
        }, observer);
      },
    );
  }

  test('completed copies keep their identity and playback across relogin and logout', () async {
    final track = _track('owned-copy');
    final writer = manager();
    await writer.enqueue(track);
    await writer.waitForIdle();
    final original = writer.entries.single;
    final originalLocalId = original.localTrack.id;
    expect(original.authorizationGeneration, 11);
    await writer.close();
    epoch = 0;
    generation = 12;
    final restored = manager();
    await restored.initialize();
    await restored.enqueue(track);
    final batch = await restored.enqueueBatch([track]);
    expect(batch.skipped, 1);
    expect(batch.accepted, 0);
    expect(restored.entries.single.id, original.id);
    expect(restored.entries.single.filePath, original.filePath);
    expect(restored.entryFor(track)?.localTrack.id, originalLocalId);
    expect(restored.entries.single.authorizationGeneration, 11);
    final reloginSource = await restored.resolveLocalSource(track);
    expect(reloginSource?.uri, File(original.filePath).uri);
    expect(ranges, [null]);
    account = null;
    generation = null;
    epoch++;
    restored.cancelForSessionChange();
    await restored.waitForIdle();
    expect(restored.entries.single.isComplete, isTrue);
    expect(restored.completedTracks.single.id, originalLocalId);
    expect(restored.completedTracks.single.sourceType, MusicSourceType.offline);
    expect(
      await File(restored.completedTracks.single.filePath).readAsBytes(),
      _audio,
    );
    await restored.close();
    final loggedOut = manager();
    await loggedOut.initialize();
    expect(loggedOut.entries.single.isComplete, isTrue);
    expect(loggedOut.completedTracks.single.id, originalLocalId);
    expect(loggedOut.completedTracks.single.filePath, original.filePath);
    final loggedOutSource = await loggedOut.resolveLocalSource(
      original.localTrack,
    );
    expect(loggedOutSource?.uri, File(original.filePath).uri);
    expect(
      await File(loggedOut.completedTracks.single.filePath).readAsBytes(),
      _audio,
    );
    expect(ranges, [null]);
  });
}
