import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/offline/data/offline_download_manager.dart';
import 'package:tuneberth/features/offline/domain/offline_download.dart';
import 'package:tuneberth/features/playback/domain/playback_source.dart';

final _bytes = List<int>.generate(4096, (index) => index % 251);
MusicTrack _track({String id = '115:1', List<int>? bytes}) {
  final data = bytes ?? _bytes;
  return MusicTrack(
    id: id,
    sourceId: id.substring(4),
    sourceType: MusicSourceType.cloud115,
    title: '离线歌曲',
    artist: '测试歌手',
    album: '测试专辑',
    fileName: '离线歌曲.flac',
    extension: 'flac',
    fileSize: data.length,
    sha1: sha1.convert(data).toString().toUpperCase(),
    pickCode: 'must-not-persist-pick-code',
    modifiedAt: 100,
    lyrics: '[00:00.00]测试歌词',
    artwork: Uri.parse('https://image.invalid/?token=must-not-persist-artwork'),
  );
}

PlaybackSource _source(MusicTrack track) => PlaybackSource(
  trackId: track.id,
  uri: Uri.parse('https://download.invalid/audio?token=must-not-persist-url'),
  headers: {
    'User-Agent': 'bound-user-agent',
    'Authorization': 'must-not-persist-authorization',
  },
);

Future<void> _until(bool Function() condition) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) fail('Condition timed out');
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

Completer<void> _releaseGate() {
  final gate = Completer<void>();
  addTearDown(() {
    if (!gate.isCompleted) gate.complete();
  });
  return gate;
}

final class _ManifestIOOverrides extends IOOverrides {
  int writes = 0;
  Future<void> Function()? beforeWrite;

  @override
  File createFile(String path) {
    final file = super.createFile(path);
    if (p.basename(path) != 'manifest.json.tmp') return file;
    return _ManifestFile(file, () async {
      writes++;
      await beforeWrite?.call();
    });
  }

  Future<T> run<T>(Future<T> Function() action) =>
      IOOverrides.runWithIOOverrides(action, this);
}

final class _ManifestFile implements File {
  _ManifestFile(this.file, this.beforeWrite);

  final File file;
  final Future<void> Function() beforeWrite;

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

void main() {
  late Directory directory;
  late List<OfflineDownloadManager> managers;
  var account = 'account-a';
  var epoch = 0;

  OfflineDownloadManager manager({
    http.Client Function()? clientFactory,
    Future<PlaybackSource> Function(MusicTrack, bool)? resolve,
    Future<void> Function(List<MusicTrack>)? sync,
    Duration timeout = const Duration(seconds: 1),
  }) {
    final created = OfflineDownloadManager(
      directory: directory,
      accountId: () => account.isEmpty ? null : account,
      sessionEpoch: () => epoch,
      resolveSource: resolve ?? (track, _) async => _source(track),
      clientFactory:
          clientFactory ??
          () => MockClient((_) async => http.Response.bytes(_bytes, 200)),
      onCompletedTracksChanged: sync,
      networkTimeout: timeout,
    );
    managers.add(created);
    return created;
  }

  setUp(() async {
    directory = await Directory.systemTemp.createTemp(
      'tuneberth_offline_test_',
    );
    managers = [];
    account = 'account-a';
    epoch = 0;
  });

  tearDown(() async {
    for (final item in managers.reversed) {
      await item.close();
    }
    await directory.delete(recursive: true);
  });

  test('streams, verifies, publishes catalog before completion, and strips secrets', () async {
    var synced = false;
    final observed = <OfflineDownloadStatus>[];
    final downloader = manager(
      clientFactory: () => MockClient.streaming((request, _) async {
        expect(request.headers['User-Agent'], 'bound-user-agent');
        expect(request.headers['Accept-Encoding'], 'identity');
        return http.StreamedResponse(
          Stream.fromIterable([_bytes.sublist(0, 1024), _bytes.sublist(1024)]),
          200,
          contentLength: _bytes.length,
        );
      }),
      sync: (tracks) async {
        if (tracks.isNotEmpty) synced = true;
      },
    );
    downloader.addListener(() {
      if (downloader.entries.isEmpty) return;
      final entry = downloader.entries.single;
      observed.add(entry.status);
      if (entry.isComplete) expect(synced, isTrue);
    });
    await downloader.enqueue(_track());
    await downloader.waitForIdle();
    final entry = downloader.entries.single;
    expect(entry.isComplete, isTrue);
    expect(entry.progress, 1);
    expect(downloader.completedBytes, _bytes.length);
    expect(entry.localTrack.sourceType, MusicSourceType.offline);
    expect(entry.localTrack.id, 'offline:${entry.id}');
    expect(await File(entry.filePath).readAsBytes(), _bytes);
    expect(
      observed,
      containsAllInOrder([
        OfflineDownloadStatus.queued,
        OfflineDownloadStatus.downloading,
        OfflineDownloadStatus.verifying,
        OfflineDownloadStatus.completed,
      ]),
    );
    final manifest = await File(p.join(directory.path, 'manifest.json'))
        .readAsString();
    expect(manifest, isNot(contains('must-not-persist')));
    expect(manifest, isNot(contains('User-Agent')));
    expect(await File('${entry.filePath}.part').exists(), isFalse);
    expect(
      (await downloader.resolveLocalSource(_track()))?.uri,
      File(entry.filePath).uri,
    );
  });

  test(
    'concurrent duplicate enqueue uses one serial transfer and one identity',
    () async {
      var requests = 0;
      final downloader = manager(
        clientFactory: () => MockClient((_) async {
          requests++;
          return http.Response.bytes(_bytes, 200);
        }),
      );
      await Future.wait([
        downloader.enqueue(_track()),
        downloader.enqueue(_track()),
      ]);
      await downloader.waitForIdle();
      expect(requests, 1);
      expect(downloader.entries, hasLength(1));
    },
  );

  test(
    'batch admits 300 jobs with one manifest write before network completion',
    () async {
      final pending = Completer<PlaybackSource>();
      final downloader = manager(
        resolve: (_, _) => pending.future,
        timeout: const Duration(seconds: 30),
      );
      await downloader.initialize();
      final io = _ManifestIOOverrides();
      final tracks = [for (var i = 0; i < 300; i++) _track(id: '115:batch-$i')];
      await io.run(() async {
        final result = await downloader.enqueueBatch(tracks);
        expect(result.accepted, 300);
        expect(result.skipped, 0);
        expect(result.failed, 0);
        expect(result.total, tracks.length);
        expect(io.writes, 1);
        expect(downloader.entries, hasLength(300));
        expect(await downloader.resolveLocalSource(tracks.first), isNull);
      });
    },
  );

  test(
    'batch counts local invalid duplicate active and completed inputs once',
    () async {
      final pending = Completer<PlaybackSource>();
      final downloader = manager(
        resolve: (track, _) => track.id == '115:active'
            ? pending.future
            : Future.value(_source(track)),
        timeout: const Duration(seconds: 30),
      );
      final complete = _track(id: '115:complete');
      final active = _track(id: '115:active');
      final fresh = _track(id: '115:fresh');
      await downloader.enqueue(complete);
      await downloader.waitForIdle();
      await downloader.enqueue(active);
      final result = await downloader.enqueueBatch([
        fresh,
        fresh,
        fresh.copyWith(id: 'local:one', sourceType: MusicSourceType.local),
        _track(id: '115:invalid').copyWith(fileSize: 0, sha1: ''),
        complete,
        active,
      ]);
      expect(result.accepted, 1);
      expect(result.skipped, 4);
      expect(result.failed, 1);
      expect(result.total, 6);
      expect(downloader.entries, hasLength(3));
    },
  );

  test(
    'concurrent batches and single admissions never duplicate an identity',
    () async {
      var requests = 0;
      final downloader = manager(
        clientFactory: () => MockClient((_) async {
          requests++;
          return http.Response.bytes(_bytes, 200);
        }),
      );
      final first = _track(id: '115:first');
      final second = _track(id: '115:second');
      final third = _track(id: '115:third');
      final results = await Future.wait([
        downloader.enqueueBatch([first, second, first]),
        downloader.enqueueBatch([second, third]),
      ]);
      await downloader.enqueue(third);
      await downloader.waitForIdle();
      expect(results.map((result) => result.accepted), [2, 1]);
      expect(results.map((result) => result.skipped), [1, 1]);
      expect(results.every((result) => result.failed == 0), isTrue);
      expect(downloader.entries, hasLength(3));
      expect(requests, 3);
    },
  );

  test('batch storage failure accepts nothing and remains retryable', () async {
    var requests = 0;
    final downloader = manager(
      clientFactory: () => MockClient((_) async {
        requests++;
        return http.Response.bytes(_bytes, 200);
      }),
    );
    await downloader.initialize();
    final blocked = Directory(p.join(directory.path, 'manifest.json.tmp'));
    await blocked.create();
    final tracks = [_track(), _track(id: '115:2')];
    final failed = await downloader.enqueueBatch(tracks);
    expect(failed.accepted, 0);
    expect(failed.failed, 2);
    expect(failed.total, 2);
    expect(requests, 0);
    expect(downloader.hasActiveDownloads, isFalse);
    expect(
      downloader.entries.every(
        (entry) => entry.status == OfflineDownloadStatus.failed,
      ),
      isTrue,
    );
    await blocked.delete();
    final recovered = await downloader.enqueueBatch(tracks);
    expect(recovered.accepted, 2);
    expect(recovered.failed, 0);
    await downloader.waitForIdle();
    expect(downloader.completedTracks, hasLength(2));
    expect(requests, 2);
  });

  test(
    'batch rejects oversized UTF-8 metadata without rejecting later small jobs',
    () async {
      final pending = Completer<PlaybackSource>();
      final downloader = manager(
        resolve: (_, _) => pending.future,
        timeout: const Duration(seconds: 30),
      );
      await downloader.initialize();
      final large = _track().copyWith(
        lyrics: '界' * ((16 * 1024 * 1024) ~/ 3 + 1),
      );
      final result = await downloader.enqueueBatch([
        large,
        _track(id: '115:small'),
      ]);
      expect(result.accepted, 1);
      expect(result.failed, 1);
      expect(result.total, 2);
      expect(downloader.entries.single.track.id, '115:small');
      expect(
        await File(p.join(directory.path, 'manifest.json')).length(),
        lessThan(16 * 1024 * 1024),
      );
    },
  );

  test(
    'batch reserves completed byte counters and digest within the byte limit',
    () async {
      final pending = Completer<PlaybackSource>();
      final downloader = manager(
        resolve: (_, _) => pending.future,
        timeout: const Duration(seconds: 30),
      );
      await downloader.initialize();
      final lyrics = '界' * ((8 * 1024 * 1024) ~/ 3);
      final result = await downloader.enqueueBatch([
        _track(id: '115:large-1').copyWith(lyrics: lyrics),
        _track(id: '115:large-2').copyWith(lyrics: lyrics),
        _track(id: '115:small'),
      ]);
      expect(result.accepted, 2);
      expect(result.failed, 1);
      final manifest = File(p.join(directory.path, 'manifest.json'));
      final saved = jsonDecode(await manifest.readAsString()) as Map;
      for (final entry in saved['entries'] as List) {
        (entry as Map)
          ..['status'] = 'downloading'
          ..['received'] = 1 << 44
          ..['total'] = 1 << 44
          ..['sha1'] = 'f' * 40;
      }
      expect(
        utf8.encode(jsonEncode(saved)).length,
        lessThanOrEqualTo(16 * 1024 * 1024),
      );
    },
  );

  test(
    'batch enforces the entry count limit without rejecting replacements',
    () async {
      final pending = Completer<PlaybackSource>();
      final downloader = manager(
        resolve: (_, _) => pending.future,
        timeout: const Duration(seconds: 30),
      );
      await downloader.initialize();
      final tracks = [
        for (var i = 0; i < 20001; i++)
          MusicTrack(
            id: '115:$i',
            sourceId: '$i',
            sourceType: MusicSourceType.cloud115,
            title: '',
            fileName: '',
            extension: 'a',
            fileSize: 1,
          ),
      ];
      final result = await downloader.enqueueBatch(tracks);
      expect(result.accepted, 20000);
      expect(result.failed, 1);
      expect(downloader.entries, hasLength(20000));
      final id = downloader.entryFor(tracks[1])!.id;
      await downloader.cancel(id);
      final replacement = await downloader.enqueueBatch([tracks[1]]);
      expect(replacement.accepted, 1);
      expect(replacement.failed, 0);
      expect(downloader.entries, hasLength(20000));
    },
  );

  test(
    'batch captures the session epoch before initialization or admission waits',
    () async {
      var requests = 0;
      final downloader = manager(
        resolve: (track, _) async {
          requests++;
          return _source(track);
        },
      );
      final pending = downloader.enqueueBatch([_track()]);
      epoch++;
      final result = await pending;
      expect(result.accepted, 0);
      expect(result.failed, 1);
      expect(downloader.entries, isEmpty);
      expect(requests, 0);
    },
  );

  test(
    'batch catalog repair verifies bytes and republishes all copies once',
    () async {
      var failCatalog = true;
      var requests = 0;
      var repairCalls = 0;
      late OfflineDownloadManager downloader;
      downloader = manager(
        sync: (tracks) async {
          if (tracks.isEmpty) return;
          if (failCatalog) throw StateError('catalog busy');
          repairCalls++;
          expect(downloader.completedTracks, isEmpty);
          expect(
            downloader.entries.every(
              (entry) => entry.status == OfflineDownloadStatus.verifying,
            ),
            isTrue,
          );
          expect(tracks, hasLength(2));
        },
        clientFactory: () => MockClient((_) async {
          requests++;
          return http.Response.bytes(_bytes, 200);
        }),
      );
      final tracks = [_track(), _track(id: '115:2')];
      await downloader.enqueueBatch(tracks);
      await downloader.waitForIdle();
      expect(
        downloader.entries.every(
          (entry) => entry.status == OfflineDownloadStatus.failed,
        ),
        isTrue,
      );
      failCatalog = false;
      final io = _ManifestIOOverrides();
      await io.run(() async {
        final result = await downloader.enqueueBatch(tracks);
        expect(result.accepted, 2);
        expect(result.failed, 0);
        expect(io.writes, 1);
      });
      expect(repairCalls, 1);
      expect(requests, 2);
      expect(downloader.completedTracks, hasLength(2));
    },
  );

  test(
    'failed batch catalog repair preserves bytes digests and repair identities',
    () async {
      var failCatalog = true;
      var requests = 0;
      List<MusicTrack> catalog = [];
      final downloader = manager(
        sync: (tracks) async {
          catalog = tracks;
          if (failCatalog && tracks.isNotEmpty) {
            throw StateError('catalog busy');
          }
        },
        clientFactory: () => MockClient((_) async {
          requests++;
          return http.Response.bytes(_bytes, 200);
        }),
      );
      final tracks = [_track(), _track(id: '115:2')];
      await downloader.enqueueBatch(tracks);
      await downloader.waitForIdle();
      final ids = downloader.entries
          .map((entry) => entry.localTrack.id)
          .toList();
      final io = _ManifestIOOverrides();
      final result = await io.run(() => downloader.enqueueBatch(tracks));
      expect(result.accepted, 0);
      expect(result.failed, 2);
      expect(io.writes, 2);
      expect(requests, 2);
      expect(downloader.completedTracks, isEmpty);
      expect(catalog.map((track) => track.id), ids);
      for (final entry in downloader.entries) {
        expect(entry.contentSha1, isNotEmpty);
        expect(await File(entry.filePath).readAsBytes(), _bytes);
      }
      failCatalog = false;
      expect((await downloader.enqueueBatch(tracks)).accepted, 2);
      expect(requests, 2);
    },
  );

  test(
    'cancel during batch catalog repair cannot revive the cancelled copy',
    () async {
      var failCatalog = true;
      final saving = Completer<void>();
      final release = _releaseGate();
      final downloader = manager(
        sync: (tracks) async {
          if (tracks.isEmpty) return;
          if (failCatalog) throw StateError('catalog busy');
          if (!saving.isCompleted) {
            saving.complete();
            await release.future;
          }
        },
      );
      final tracks = [_track(), _track(id: '115:2')];
      await downloader.enqueueBatch(tracks);
      await downloader.waitForIdle();
      final first = downloader.entries.first.id;
      failCatalog = false;
      final repairing = downloader.enqueueBatch(tracks);
      await saving.future;
      await downloader.cancel(first);
      release.complete();
      final result = await repairing;
      expect(result.accepted, 1);
      expect(result.failed, 1);
      expect(downloader.entries.first.status, OfflineDownloadStatus.cancelled);
      expect(downloader.completedTracks, hasLength(1));
    },
  );

  test('close during batch manifest commit cancels work and retains lock until drained', () async {
    var requests = 0;
    var notifications = 0;
    final downloader = manager(
      resolve: (track, _) async {
        requests++;
        return _source(track);
      },
    );
    await downloader.initialize();
    downloader.addListener(() => notifications++);
    final writing = Completer<void>();
    final release = _releaseGate();
    final io = _ManifestIOOverrides()
      ..beforeWrite = () async {
        if (!writing.isCompleted) {
          writing.complete();
          await release.future;
        }
      };
    await io.run(() async {
      final batch = downloader.enqueueBatch([_track()]);
      await writing.future;
      final closing = downloader.close();
      final count = notifications;
      release.complete();
      final result = await batch;
      await closing;
      expect(result.accepted, 0);
      expect(result.failed, 1);
      expect(notifications, count);
    });
    expect(requests, 0);
    expect(downloader.entries.single.status, OfflineDownloadStatus.cancelled);
    final restored = manager();
    await restored.initialize();
    expect(restored.entries.single.status, OfflineDownloadStatus.cancelled);
  });

  test('cancel during batch first write never drops an existing catalog repair link', () async {
    var failCatalog = true;
    final favorites = <String>{};
    final snapshots = <Set<String>>[];
    final downloader = manager(
      sync: (tracks) async {
        final ids = tracks.map((track) => track.id).toSet();
        snapshots.add(ids);
        favorites.retainAll(ids);
        if (failCatalog && tracks.isNotEmpty) throw StateError('catalog busy');
      },
    );
    final track = _track();
    await downloader.enqueue(track);
    await downloader.waitForIdle();
    final entry = downloader.entries.single;
    favorites.add(entry.localTrack.id);
    snapshots.clear();
    failCatalog = false;
    final writing = Completer<void>();
    final release = _releaseGate();
    final io = _ManifestIOOverrides()
      ..beforeWrite = () async {
        if (!writing.isCompleted) {
          writing.complete();
          await release.future;
        }
      };
    await io.run(() async {
      final repair = downloader.enqueueBatch([track]);
      await writing.future;
      final cancellation = downloader.cancel(entry.id);
      await _until(
        () =>
            downloader.entries.single.status == OfflineDownloadStatus.cancelled,
      );
      release.complete();
      final result = await repair;
      await cancellation;
      expect(result.accepted, 0);
      expect(result.failed, 1);
    });
    expect(favorites, {entry.localTrack.id});
    expect(snapshots, isNotEmpty);
    expect(snapshots.every((ids) => ids.contains(entry.localTrack.id)), isTrue);
    expect(downloader.entries.single.contentSha1, entry.contentSha1);
    expect(await File(entry.filePath).readAsBytes(), _bytes);
    expect(downloader.completedTracks, isEmpty);
  });

  for (final changeAccount in [false, true]) {
    for (final waitBehindBatch in [false, true]) {
      test(
        'single enqueue rejects ${changeAccount ? 'account' : 'same-account epoch'} change during ${waitBehindBatch ? 'batch admission wait' : 'its manifest commit'}',
        () async {
          var requests = 0;
          final downloader = manager(
            resolve: (track, _) async {
              requests++;
              return _source(track);
            },
          );
          await downloader.initialize();
          final writing = Completer<void>();
          final release = _releaseGate();
          final io = _ManifestIOOverrides()
            ..beforeWrite = () async {
              if (!writing.isCompleted) {
                writing.complete();
                await release.future;
              }
            };
          await io.run(() async {
            final batch = waitBehindBatch
                ? downloader.enqueueBatch([_track(id: '115:blocker')])
                : null;
            final enqueue = waitBehindBatch
                ? null
                : downloader.enqueue(_track());
            final ownRejected = enqueue == null
                ? null
                : expectLater(enqueue, throwsStateError);
            await writing.future;
            final waiting = waitBehindBatch
                ? downloader.enqueue(_track())
                : null;
            final waitingRejected = waiting == null
                ? null
                : expectLater(waiting, throwsStateError);
            if (changeAccount) account = 'account-b';
            epoch++;
            // Deliberately do not call cancelForSessionChange: admission itself
            // must reject a stale click, including a same-account new epoch.
            release.complete();
            await ownRejected;
            await waitingRejected;
            if (batch != null) expect((await batch).accepted, 0);
          });
          expect(requests, 0);
          expect(downloader.hasActiveDownloads, isFalse);
          expect(
            downloader.entries.every((entry) => entry.accountId == 'account-a'),
            isTrue,
          );
          if (waitBehindBatch) {
            expect(
              downloader.entries.any((entry) => entry.track.id == _track().id),
              isFalse,
            );
          } else {
            expect(
              downloader.entries.single.status,
              OfflineDownloadStatus.cancelled,
            );
          }
        },
      );
    }

    test(
      'network retry retains its captured ${changeAccount ? 'account' : 'epoch'} while waiting behind a batch',
      () async {
        var requests = 0;
        final downloader = manager(
          clientFactory: () => MockClient((_) async {
            requests++;
            return http.Response('failed', 500);
          }),
        );
        await downloader.enqueue(_track());
        await downloader.waitForIdle();
        final failed = downloader.entries.single;
        final writing = Completer<void>();
        final release = _releaseGate();
        final io = _ManifestIOOverrides()
          ..beforeWrite = () async {
            if (!writing.isCompleted) {
              writing.complete();
              await release.future;
            }
          };
        await io.run(() async {
          final batch = downloader.enqueueBatch([_track(id: '115:blocker')]);
          await writing.future;
          final retry = downloader.retry(failed.id);
          final rejected = expectLater(retry, throwsStateError);
          if (changeAccount) account = 'account-b';
          epoch++;
          release.complete();
          expect((await batch).accepted, 0);
          await rejected;
        });
        expect(requests, 1);
        expect(downloader.entries.first.status, OfflineDownloadStatus.failed);
        expect(downloader.entries.first.accountId, 'account-a');
      },
    );
  }

  for (final removeEntry in [false, true]) {
    for (final failWrite in [false, true]) {
      test(
        '${removeEntry ? 'remove' : 'cancel'} during single enqueue ${failWrite ? 'failed' : 'successful'} first write keeps its ownership',
        () async {
          var requests = 0;
          final downloader = manager(
            resolve: (track, _) async {
              requests++;
              return _source(track);
            },
          );
          await downloader.initialize();
          final writing = Completer<void>();
          final release = _releaseGate();
          final io = _ManifestIOOverrides()
            ..beforeWrite = () async {
              if (!writing.isCompleted) {
                writing.complete();
                await release.future;
                if (failWrite) {
                  throw const FileSystemException(
                    'injected manifest write failure',
                  );
                }
              }
            };
          await io.run(() async {
            final enqueue = downloader.enqueue(_track());
            final rejected = expectLater(enqueue, throwsStateError);
            await writing.future;
            final id = downloader.entries.single.id;
            final change = removeEntry
                ? downloader.remove(id)
                : downloader.cancel(id);
            await _until(
              () =>
                  downloader.entries.single.status ==
                  OfflineDownloadStatus.cancelled,
            );
            release.complete();
            await rejected;
            await change;
          });
          expect(requests, 0);
          expect(downloader.hasActiveDownloads, isFalse);
          if (removeEntry) {
            expect(downloader.entries, isEmpty);
          } else {
            expect(
              downloader.entries.single.status,
              OfflineDownloadStatus.cancelled,
            );
            expect(downloader.entries.single.errorMessage, isNull);
          }
        },
      );
    }
  }

  test(
    'verified catalog-only retry still repairs a device copy after logout',
    () async {
      var failCatalog = true;
      var requests = 0;
      final downloader = manager(
        sync: (tracks) async {
          if (failCatalog && tracks.isNotEmpty) {
            throw StateError('catalog unavailable');
          }
        },
        clientFactory: () => MockClient((_) async {
          requests++;
          return http.Response.bytes(_bytes, 200);
        }),
      );
      await downloader.enqueue(_track());
      await downloader.waitForIdle();
      final entry = downloader.entries.single;
      expect(entry.status, OfflineDownloadStatus.failed);
      expect(entry.contentSha1, isNotEmpty);
      account = '';
      epoch++;
      failCatalog = false;
      await downloader.retry(entry.id);
      expect(requests, 1);
      expect(downloader.entries.single.isComplete, isTrue);
      expect(
        (await downloader.resolveLocalSource(entry.localTrack))?.uri,
        File(entry.filePath).uri,
      );
    },
  );

  for (final retryActive in [false, true]) {
    test(
      'duplicate ${retryActive ? 'retry' : 'single enqueue'} returns and permits another admission while the existing transfer is held',
      () async {
        final pending = Completer<PlaybackSource>();
        addTearDown(() {
          if (!pending.isCompleted) pending.complete(_source(_track()));
        });
        final downloader = manager(
          resolve: (track, _) => track.id == '115:1'
              ? pending.future
              : Future.value(_source(track)),
          timeout: const Duration(seconds: 30),
        );
        await downloader.enqueue(_track());
        final original = downloader.entries.single;
        final duplicate = retryActive
            ? downloader.retry(original.id)
            : downloader.enqueue(_track());
        await duplicate.timeout(const Duration(seconds: 1));
        expect(downloader.entries, hasLength(1));
        expect(downloader.entries.single.isActive, isTrue);
        await downloader
            .enqueue(_track(id: '115:2'))
            .timeout(const Duration(seconds: 1));
        expect(pending.isCompleted, isFalse);
        expect(downloader.entries, hasLength(2));
        expect(downloader.entries.last.status, OfflineDownloadStatus.queued);
        pending.complete(_source(_track()));
        await downloader.waitForIdle();
        expect(downloader.entries.every((entry) => entry.isComplete), isTrue);
      },
    );
  }

  test(
    'serial queue completes later tracks after an earlier failure',
    () async {
      final order = <String>[];
      final downloader = manager(
        resolve: (track, _) async {
          order.add(track.id);
          return _source(track);
        },
        clientFactory: () => MockClient(
          (_) async => order.length == 1
              ? http.Response('fail', 500)
              : http.Response.bytes(_bytes, 200),
        ),
      );
      await downloader.enqueue(_track());
      await downloader.enqueue(_track(id: '115:2'));
      await downloader.waitForIdle();
      expect(order, ['115:1', '115:2']);
      expect(downloader.entries.map((e) => e.status), [
        OfflineDownloadStatus.failed,
        OfflineDownloadStatus.completed,
      ]);
    },
  );

  for (final variant in [
    'truncated',
    'oversized',
    'wrong-sha1',
    'partial-response',
    'html-header',
    'html-body',
    'json',
  ]) {
    test('rejects $variant and never promotes its partial file', () async {
      var data = _bytes;
      var code = 200;
      final headers = <String, String>{};
      if (variant == 'truncated') data = _bytes.sublist(0, _bytes.length - 1);
      if (variant == 'oversized') data = [..._bytes, 1];
      if (variant == 'wrong-sha1') {
        data = [for (final b in _bytes) (b + 1) % 256];
      }
      if (variant == 'partial-response') code = 206;
      if (variant == 'html-header') headers['content-type'] = 'text/html';
      if (variant == 'json') headers['content-type'] = 'application/json';
      if (variant == 'html-body') {
        data = utf8.encode('<!doctype html><html>Error</html>');
      }
      final track = variant == 'html-body' ? _track(bytes: data) : _track();
      final downloader = manager(
        clientFactory: () => MockClient.streaming(
          (_, _) async =>
              http.StreamedResponse(Stream.value(data), code, headers: headers),
        ),
      );
      await downloader.enqueue(track);
      await downloader.waitForIdle();
      expect(downloader.entries.single.status, OfflineDownloadStatus.failed);
      expect(downloader.completedTracks, isEmpty);
      expect(await File(downloader.entries.single.filePath).exists(), isFalse);
      expect(
        await File('${downloader.entries.single.filePath}.part').exists(),
        variant == 'truncated' ? isTrue : isFalse,
      );
    });
  }

  test(
    'fresh URL is resolved once for 403 and retry forwards bound headers',
    () async {
      final refreshes = <bool>[];
      var requests = 0;
      final downloader = manager(
        resolve: (track, refresh) async {
          refreshes.add(refresh);
          return _source(track);
        },
        clientFactory: () => MockClient((_) async {
          requests++;
          return requests == 1
              ? http.Response('', 403)
              : http.Response.bytes(_bytes, 200);
        }),
      );
      await downloader.enqueue(_track());
      await downloader.waitForIdle();
      expect(refreshes, [false, true]);
      expect(downloader.entries.single.isComplete, isTrue);
    },
  );

  test(
    'cancel abandons a pending URL lookup and late source cannot download',
    () async {
      final pending = Completer<PlaybackSource>();
      var requests = 0;
      var resolving = false;
      final downloader = manager(
        resolve: (track, _) {
          resolving = true;
          return pending.future;
        },
        clientFactory: () => MockClient((_) async {
          requests++;
          return http.Response.bytes(_bytes, 200);
        }),
      );
      await downloader.enqueue(_track());
      await _until(() => resolving);
      await downloader
          .cancel(downloader.entries.single.id)
          .timeout(const Duration(seconds: 1));
      expect(downloader.entries.single.status, OfflineDownloadStatus.cancelled);
      pending.complete(_source(_track()));
      await downloader.waitForIdle();
      expect(requests, 0);
    },
  );

  test(
    'cancel then immediate retry cannot be overwritten by the old run',
    () async {
      var requests = 0;
      final started = Completer<void>();
      final stream = StreamController<List<int>>();
      final downloader = manager(
        clientFactory: () => MockClient.streaming((_, _) async {
          requests++;
          if (requests == 1) {
            started.complete();
            return http.StreamedResponse(
              stream.stream,
              200,
              contentLength: _bytes.length,
            );
          }
          return http.StreamedResponse(
            Stream.value(_bytes),
            200,
            contentLength: _bytes.length,
          );
        }),
      );
      await downloader.enqueue(_track());
      await started.future;
      await _until(
        () =>
            downloader.entries.single.status ==
            OfflineDownloadStatus.downloading,
      );
      final id = downloader.entries.single.id;
      final cancellation = downloader.cancel(id);
      await _until(
        () =>
            downloader.entries.single.status == OfflineDownloadStatus.cancelled,
      );
      final retry = downloader.retry(id);
      await cancellation;
      await retry;
      await downloader.waitForIdle();
      await stream.close();
      expect(requests, 2);
      expect(downloader.entries.single.isComplete, isTrue);
    },
  );

  test(
    'session change cancels active and queued work and isolates cloud reuse',
    () async {
      final pending = Completer<PlaybackSource>();
      var resolves = 0;
      final downloader = manager(
        resolve: (track, _) {
          resolves++;
          return pending.future;
        },
      );
      await downloader.enqueue(_track());
      await downloader.enqueue(_track(id: '115:2'));
      await _until(() => resolves == 1);
      account = 'account-b';
      epoch++;
      downloader.cancelForSessionChange();
      await downloader.waitForIdle();
      pending.complete(_source(_track()));
      expect(
        downloader.entries.every(
          (e) => e.status == OfflineDownloadStatus.cancelled,
        ),
        isTrue,
      );
      expect(downloader.entryFor(_track()), isNull);
      expect(resolves, 1);
    },
  );

  test('complete copies survive restart/logout, but cloud identities are account and version scoped', () async {
    final first = manager();
    await first.enqueue(_track());
    await first.waitForIdle();
    final original = first.entries.single;
    await first.close();
    final restored = manager(
      resolve: (_, _) => throw StateError('No network permitted'),
    );
    await restored.initialize();
    expect(restored.completedTracks, hasLength(1));
    expect(restored.entryFor(_track().copyWith(modifiedAt: 101)), isNull);
    account = 'account-b';
    epoch++;
    expect(restored.entryFor(_track()), isNull);
    expect(await restored.resolveLocalSource(_track()), isNull);
    account = '';
    epoch++;
    final source = await restored.resolveLocalSource(original.localTrack);
    expect(source?.uri, File(original.filePath).uri);
    expect(restored.completedTracks.single.lyrics, '[00:00.00]测试歌词');
  });

  test(
    'same-sized corruption is caught before offline or cloud playback',
    () async {
      final downloader = manager();
      await downloader.enqueue(_track());
      await downloader.waitForIdle();
      final entry = downloader.entries.single;
      await File(entry.filePath).writeAsBytes(List.filled(_bytes.length, 0));
      expect(await downloader.resolveLocalSource(entry.localTrack), isNull);
      expect(downloader.entries.single.status, OfflineDownloadStatus.failed);
      expect(await downloader.resolveLocalSource(_track()), isNull);
    },
  );

  test('missing file is downgraded at restart and interrupted jobs never auto resume', () async {
    final first = manager();
    await first.enqueue(_track());
    await first.waitForIdle();
    final entry = first.entries.single;
    await first.close();
    await File(entry.filePath).delete();
    final manifest = File(p.join(directory.path, 'manifest.json'));
    final decoded =
        jsonDecode(await manifest.readAsString()) as Map<String, dynamic>;
    ((decoded['entries'] as List).single as Map)['status'] = 'downloading';
    await manifest.writeAsString(jsonEncode(decoded));
    final part = File('${entry.filePath}.part');
    await part.writeAsBytes([1, 2, 3]);
    var requests = 0;
    final restored = manager(
      resolve: (track, _) async {
        requests++;
        return _source(track);
      },
    );
    await restored.initialize();
    expect(restored.entries.single.status, OfflineDownloadStatus.failed);
    expect(restored.completedTracks, isEmpty);
    expect(await part.exists(), isFalse);
    expect(requests, 0);
  });

  test(
    'catalog failure retains verified bytes and retry only republishes catalog',
    () async {
      var failCatalog = true;
      var requests = 0;
      final downloader = manager(
        sync: (tracks) async {
          if (failCatalog && tracks.isNotEmpty) {
            throw StateError('database busy');
          }
        },
        clientFactory: () => MockClient((_) async {
          requests++;
          return http.Response.bytes(_bytes, 200);
        }),
      );
      await downloader.enqueue(_track());
      await downloader.waitForIdle();
      final failed = downloader.entries.single;
      expect(failed.status, OfflineDownloadStatus.failed);
      expect(failed.contentSha1, isNotEmpty);
      expect(await File(failed.filePath).exists(), isTrue);
      failCatalog = false;
      await downloader.retry(failed.id);
      expect(downloader.entries.single.isComplete, isTrue);
      expect(requests, 1);
    },
  );

  test('session change while completion catalog is saving rolls back late completion', () async {
    final saving = Completer<void>();
    final release = _releaseGate();
    List<MusicTrack> catalog = [];
    final downloader = manager(
      sync: (tracks) async {
        if (tracks.isNotEmpty && !saving.isCompleted) {
          saving.complete();
          await release.future;
        }
        catalog = tracks;
      },
    );
    await downloader.enqueue(_track());
    await saving.future;
    account = 'account-b';
    epoch++;
    downloader.cancelForSessionChange();
    release.complete();
    await downloader.waitForIdle();
    expect(downloader.entries.single.status, OfflineDownloadStatus.cancelled);
    expect(catalog.single.id, downloader.entries.single.localTrack.id);
    expect(downloader.completedTracks, isEmpty);
  });

  test(
    'enqueue persistence failure can be retried after storage recovers',
    () async {
      final downloader = manager();
      await downloader.initialize();
      final blockedTemporary = Directory(
        p.join(directory.path, 'manifest.json.tmp'),
      );
      await blockedTemporary.create();
      await expectLater(downloader.enqueue(_track()), throwsStateError);
      expect(downloader.entries.single.status, OfflineDownloadStatus.failed);
      expect(downloader.hasActiveDownloads, isFalse);
      await blockedTemporary.delete();
      await downloader.retry(downloader.entries.single.id);
      await downloader.waitForIdle();
      expect(downloader.entries.single.isComplete, isTrue);
    },
  );

  test(
    'corrupt manifest is preserved and unrelated files are never removed',
    () async {
      await File(p.join(directory.path, 'manifest.json'))
          .writeAsString('{invalid');
      final unrelated = File(p.join(directory.path, 'my-original.flac.part'));
      await unrelated.writeAsBytes([1, 2]);
      final downloader = manager();
      await expectLater(downloader.initialize(), throwsStateError);
      expect(downloader.entries, isEmpty);
      expect(
        await File(p.join(directory.path, 'manifest.json')).readAsString(),
        '{invalid',
      );
      expect(await unrelated.exists(), isTrue);
      final backups = await directory
          .list()
          .where(
            (file) => p.basename(file.path).startsWith('manifest.corrupt.'),
          )
          .toList();
      expect(backups, hasLength(1));
      expect(await File(backups.single.path).readAsString(), '{invalid');
    },
  );

  test('pending catalog never leaks completed state through unrelated notifications', () async {
    final saving = Completer<void>();
    final release = _releaseGate();
    var mayExposeFirst = false;
    var leaks = 0;
    final downloader = manager(
      sync: (tracks) async {
        if (tracks.any((track) => track.sourceId == '1') &&
            !saving.isCompleted) {
          saving.complete();
          await release.future;
          mayExposeFirst = true;
        }
      },
    );
    downloader.addListener(() {
      if (!mayExposeFirst &&
          downloader.entries.any(
            (e) => e.track.sourceId == '1' && e.isComplete,
          )) {
        leaks++;
      }
    });
    await downloader.enqueue(_track());
    await saving.future;
    expect(downloader.entries.single.status, OfflineDownloadStatus.verifying);
    expect(
      downloader.entryFor(_track())?.status,
      OfflineDownloadStatus.verifying,
    );
    expect(downloader.completedTracks, isEmpty);
    expect(downloader.completedBytes, 0);
    await downloader.enqueue(_track(id: '115:2'));
    expect(leaks, 0);
    expect(downloader.entries.first.status, OfflineDownloadStatus.verifying);
    release.complete();
    await downloader.waitForIdle();
    expect(downloader.completedTracks, hasLength(2));
    expect(leaks, 0);
  });

  test('catalog-only retry can be cancelled without a download run and cannot revive', () async {
    var initialFailure = true;
    final saving = Completer<void>();
    final release = _releaseGate();
    List<MusicTrack> catalog = [];
    final downloader = manager(
      sync: (tracks) async {
        if (tracks.isNotEmpty) {
          if (initialFailure) throw StateError('catalog unavailable');
          if (!saving.isCompleted) {
            saving.complete();
            await release.future;
          }
        }
        catalog = tracks;
      },
    );
    await downloader.enqueue(_track());
    await downloader.waitForIdle();
    final id = downloader.entries.single.id;
    expect(downloader.entries.single.status, OfflineDownloadStatus.failed);
    initialFailure = false;
    final retry = downloader.retry(id);
    await saving.future;
    expect(downloader.entries.single.status, OfflineDownloadStatus.verifying);
    await downloader.cancel(id);
    release.complete();
    await retry;
    expect(downloader.entries.single.status, OfflineDownloadStatus.cancelled);
    expect(downloader.completedTracks, isEmpty);
    expect(catalog.single.id, downloader.entries.single.localTrack.id);
  });

  test('remove deletes owned bytes, manifest, and catalog entry', () async {
    List<MusicTrack> catalog = [];
    final downloader = manager(sync: (tracks) async => catalog = tracks);
    await downloader.enqueue(_track());
    await downloader.waitForIdle();
    final entry = downloader.entries.single;
    await downloader.remove(entry.id);
    expect(await File(entry.filePath).exists(), isFalse);
    expect(downloader.entries, isEmpty);
    expect(catalog, isEmpty);
    final saved = jsonDecode(
      await File(p.join(directory.path, 'manifest.json')).readAsString(),
    ) as Map;
    expect(saved['entries'], isEmpty);
  });

  test(
    'network exception details never enter manifest or public errors',
    () async {
      final downloader = manager(
        clientFactory: () => MockClient((_) async {
          throw http.ClientException(
            'https://cdn.invalid/?token=must-not-persist-raw-error',
          );
        }),
      );
      await downloader.enqueue(_track());
      await downloader.waitForIdle();
      expect(downloader.entries.single.errorMessage, '下载失败，请检查网络后重试');
      final manifest = await File(p.join(directory.path, 'manifest.json'))
          .readAsString();
      expect(manifest, isNot(contains('must-not-persist')));
    },
  );

  test('real HTTP cancellation aborts streaming transfer and checkpoints its partial', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final responses = <HttpResponse>[];
    final subscription = server.listen((request) async {
      final response = request.response;
      responses.add(response);
      response.contentLength = _bytes.length;
      response.bufferOutput = false;
      response.headers.contentType = ContentType.binary;
      response.add(_bytes.sublist(0, 512));
      try {
        await response.flush();
      } catch (_) {
        // Cancellation closes this intentionally stalled body.
      }
    });
    addTearDown(() async {
      for (final response in responses) {
        unawaited(response.close().catchError((Object _) => response));
      }
      await server.close(force: true);
      await subscription.cancel();
    });
    final downloader = manager(
      clientFactory: () => IOClient(HttpClient()..findProxy = (_) => 'DIRECT'),
      resolve: (track, _) async => PlaybackSource(
        trackId: track.id,
        uri: Uri.parse('http://127.0.0.1:${server.port}/song'),
      ),
    );
    await downloader.enqueue(_track());
    await _until(
      () =>
          downloader.entries.single.receivedBytes == 512 ||
          downloader.entries.single.status == OfflineDownloadStatus.failed,
    );
    expect(
      downloader.entries.single.status,
      OfflineDownloadStatus.downloading,
      reason: downloader.entries.single.errorMessage,
    );
    final entry = downloader.entries.single;
    await downloader.cancel(entry.id).timeout(const Duration(seconds: 2));
    await downloader.waitForIdle();
    expect(downloader.entries.single.status, OfflineDownloadStatus.cancelled);
    expect(await File('${entry.filePath}.part').length(), 512);
    expect(await File('${entry.filePath}.part.resume.json').exists(), isTrue);
    expect(await File(entry.filePath).exists(), isFalse);
  });

  test(
    'stream idle timeout fails cleanly and does not strand the queue',
    () async {
      final stalled = StreamController<List<int>>();
      final downloader = manager(
        timeout: const Duration(milliseconds: 40),
        clientFactory: () => MockClient.streaming(
          (_, _) async => http.StreamedResponse(stalled.stream, 200),
        ),
      );
      await downloader.enqueue(_track());
      await downloader.waitForIdle().timeout(const Duration(seconds: 2));
      await stalled.close();
      expect(downloader.entries.single.status, OfflineDownloadStatus.failed);
      expect(downloader.hasActiveDownloads, isFalse);
      expect(
        await File('${downloader.entries.single.filePath}.part').exists(),
        isFalse,
      );
    },
  );

  test(
    'close cancels delayed resolution and never notifies after disposal',
    () async {
      final pending = Completer<PlaybackSource>();
      var requests = 0;
      var notifications = 0;
      final downloader = manager(
        resolve: (_, _) => pending.future,
        clientFactory: () => MockClient((_) async {
          requests++;
          return http.Response.bytes(_bytes, 200);
        }),
      );
      downloader.addListener(() => notifications++);
      await downloader.enqueue(_track());
      await downloader.close().timeout(const Duration(seconds: 2));
      final count = notifications;
      pending.complete(_source(_track()));
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(requests, 0);
      expect(notifications, count);
      expect(downloader.entries.single.status, OfflineDownloadStatus.cancelled);
    },
  );

  test(
    'manifest paths and extensions cannot redirect removal outside cache',
    () async {
      final first = manager();
      await first.enqueue(_track());
      await first.waitForIdle();
      await first.close();
      final manifest = File(p.join(directory.path, 'manifest.json'));
      final raw = jsonDecode(await manifest.readAsString()) as Map;
      final record = (raw['entries'] as List).single as Map;
      final outside = File(p.join(directory.path, 'preserve-original.flac'));
      await outside.writeAsBytes(_bytes);
      record['filePath'] = outside.path;
      (record['track'] as Map)['extension'] = '../../preserve-original.flac';
      await manifest.writeAsString(jsonEncode(raw));
      final restored = manager();
      await restored.initialize();
      final entry = restored.entries.single;
      expect(entry.filePath, endsWith('${entry.id}.audio'));
      await restored.remove(entry.id);
      expect(await outside.readAsBytes(), _bytes);
    },
  );

  test(
    'oversized new metadata is rejected before changing a readable manifest',
    () async {
      final downloader = manager();
      await downloader.initialize();
      final manifest = File(p.join(directory.path, 'manifest.json'));
      final before = await manifest.readAsString();
      final large = _track().copyWith(lyrics: 'x' * (16 * 1024 * 1024));
      await expectLater(downloader.enqueue(large), throwsStateError);
      expect(downloader.entries, isEmpty);
      expect(downloader.hasActiveDownloads, isFalse);
      expect(await manifest.readAsString(), before);
      await downloader.enqueue(_track());
      await downloader.waitForIdle();
      expect(downloader.entries.single.isComplete, isTrue);
    },
  );

  test('second manager cannot clean active partials or overwrite the owning manifest', () async {
    final stream = StreamController<List<int>>();
    final first = manager(
      clientFactory: () => MockClient.streaming(
        (_, _) async => http.StreamedResponse(
          stream.stream,
          200,
          contentLength: _bytes.length,
        ),
      ),
    );
    await first.enqueue(_track());
    await _until(
      () => first.entries.single.status == OfflineDownloadStatus.downloading,
    );
    stream.add(_bytes.sublist(0, 512));
    await _until(() => first.entries.single.receivedBytes == 512);
    final part = File('${first.entries.single.filePath}.part');
    final manifest = File(p.join(directory.path, 'manifest.json'));
    final saved = await manifest.readAsString();
    final second = manager();
    await expectLater(second.initialize(), throwsStateError);
    await second.close();
    expect(await part.length(), 512);
    expect(await manifest.readAsString(), saved);
    await first.cancel(first.entries.single.id);
    await stream.close();
    await first.close();
    final replacement = manager();
    await replacement.initialize();
    expect(replacement.entries.single.status, OfflineDownloadStatus.cancelled);
  });

  test('closed uninitialized manager cannot create a directory or acquire its lock', () async {
    await directory.delete();
    final downloader = manager();
    await downloader.close();
    expect(() => downloader.initialize(), throwsStateError);
    await expectLater(downloader.enqueue(_track()), throwsStateError);
    expect(await downloader.resolveLocalSource(_track()), isNull);
    expect(await directory.exists(), isFalse);
    // Restore the fixture root for teardown without opening the closed manager.
    await directory.create();
  });

  test('Windows sharing conflict rejects this attempt without invalidating verified copy', () async {
    final downloader = manager();
    await downloader.enqueue(_track());
    await downloader.waitForIdle();
    final entry = downloader.entries.single;
    final script = File(p.join(directory.path, 'hold-file.ps1'));
    final ready = File(p.join(directory.path, 'holder.ready'));
    final release = File(p.join(directory.path, 'holder.release'));
    await script.writeAsString(r'''
param([string]$FilePath, [string]$ReadyPath, [string]$ReleasePath)
$stream = [System.IO.File]::Open($FilePath, 'Open', 'ReadWrite', 'None')
try {
  [System.IO.File]::WriteAllText($ReadyPath, 'LOCKED')
  while (-not [System.IO.File]::Exists($ReleasePath)) {
    [System.Threading.Thread]::Sleep(20)
  }
} finally {
  $stream.Dispose()
}
''');
    final process = await Process.start('powershell.exe', [
      '-NoProfile',
      '-NonInteractive',
      '-ExecutionPolicy',
      'Bypass',
      '-File',
      script.path,
      entry.filePath,
      ready.path,
      release.path,
    ]);
    final stderr = const Utf8Decoder(allowMalformed: true)
        .bind(process.stderr)
        .join();
    final stdout = process.stdout.drain<void>();
    var exited = false;
    try {
      final deadline = DateTime.now().add(const Duration(seconds: 10));
      while (!await ready.exists() && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(
        await ready.exists(),
        isTrue,
        reason: 'Windows file holder did not acquire the test file',
      );
      expect(await downloader.resolveLocalSource(entry.localTrack), isNull);
      expect(downloader.entries.single.status, OfflineDownloadStatus.completed);
      await release.writeAsString('release');
      await process.stdin.close();
      expect(
        await process.exitCode.timeout(const Duration(seconds: 5)),
        0,
        reason: await stderr,
      );
      exited = true;
      expect(await downloader.resolveLocalSource(entry.localTrack), isNotNull);
      expect(downloader.entries.single.status, OfflineDownloadStatus.completed);
    } finally {
      if (!exited) {
        process.kill();
        await process.exitCode;
      }
      await stdout;
      await stderr;
    }
  }, skip: !Platform.isWindows);
}
