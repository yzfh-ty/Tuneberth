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

final _audio = List<int>.generate(32768, (index) => (index * 13) % 251);
const _prefixBytes = 4096;

MusicTrack _track([String id = 'pause']) => MusicTrack(
  id: '115:$id',
  sourceId: id,
  sourceType: MusicSourceType.cloud115,
  title: '暂停与继续 $id',
  extension: 'flac',
  fileSize: _audio.length,
  sha1: sha1.convert(_audio).toString(),
  modifiedAt: 456,
);

PlaybackSource _source(MusicTrack track) => PlaybackSource(
  trackId: track.id,
  uri: Uri.https('pause.invalid', '/${track.sourceId}'),
);

http.StreamedResponse _full() => http.StreamedResponse(
  Stream.value(_audio),
  200,
  contentLength: _audio.length,
);

http.StreamedResponse _suffix() => http.StreamedResponse(
  Stream.value(_audio.sublist(_prefixBytes)),
  206,
  contentLength: _audio.length - _prefixBytes,
  headers: {
    'content-range':
        'bytes $_prefixBytes-${_audio.length - 1}/${_audio.length}',
  },
);

Future<void> _until(bool Function() done) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (!done()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('Offline download did not settle');
    }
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
    if (!path.endsWith('manifest.json.tmp')) return file;
    return _ManifestFile(file, () async {
      if (!armed) return;
      armed = false;
      entered.complete();
      await release.future;
    });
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
    if (!path.endsWith('.part.resume.json')) return file;
    return _PromotionFile(file, () async {
      if (!armed) return;
      armed = false;
      entered.complete();
      await release.future;
    });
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

final class _CheckpointReadOverrides extends IOOverrides {
  final entered = Completer<void>();
  final release = Completer<void>();
  bool armed = false;
  @override
  File createFile(String path) {
    final file = super.createFile(path);
    if (!path.endsWith('.part.resume.json')) return file;
    return _CheckpointReadFile(file, () async {
      if (!armed) return;
      armed = false;
      entered.complete();
      await release.future;
    });
  }
}

final class _CheckpointReadFile implements File {
  _CheckpointReadFile(this.file, this.beforeRead);
  final File file;
  final Future<void> Function() beforeRead;
  @override
  String get path => file.path;
  @override
  Future<int> length() => file.length();
  @override
  Future<bool> exists() => file.exists();
  @override
  Future<String> readAsString({Encoding encoding = utf8}) async {
    await beforeRead();
    return file.readAsString(encoding: encoding);
  }

  @override
  Future<FileSystemEntity> delete({bool recursive = false}) =>
      file.delete(recursive: recursive);
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _HashObservationOverrides extends IOOverrides {
  _HashObservationOverrides(this.watchedPath);
  final String watchedPath;
  final hashed = Completer<void>();
  @override
  File createFile(String path) {
    final file = super.createFile(path);
    if (path != watchedPath) return file;
    return _HashObservedFile(file, () {
      if (!hashed.isCompleted) hashed.complete();
    });
  }
}

final class _HashObservedFile implements File {
  _HashObservedFile(this.file, this.onHashClose);
  final File file;
  final void Function() onHashClose;
  @override
  String get path => file.path;
  @override
  Future<int> length() => file.length();
  @override
  Future<RandomAccessFile> open({FileMode mode = FileMode.read}) async =>
      _HashObservedReader(await file.open(mode: mode), onHashClose);
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _HashObservedReader implements RandomAccessFile {
  _HashObservedReader(this.reader, this.onClose);
  final RandomAccessFile reader;
  final void Function() onClose;
  @override
  Future<int> readInto(List<int> buffer, [int start = 0, int? end]) =>
      reader.readInto(buffer, start, end);
  @override
  Future<void> close() async {
    await reader.close();
    onClose();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late Directory directory;
  late List<OfflineDownloadManager> managers;
  late List<Completer<void>> barriers;
  late List<StreamController<List<int>>> bodies;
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
    Future<http.StreamedResponse> Function(http.BaseRequest)? handle,
    Future<PlaybackSource> Function(MusicTrack, bool)? resolve,
    Future<void> Function(List<MusicTrack>)? sync,
    int? quota,
  }) {
    final result = OfflineDownloadManager(
      directory: directory,
      accountId: () => account,
      sessionEpoch: () => epoch,
      resolveSource: resolve ?? (track, _) async => _source(track),
      clientFactory: () => MockClient.streaming(
        (request, _) async => handle == null ? _full() : handle(request),
      ),
      onCompletedTracksChanged: sync,
      storageQuotaBytes: quota,
      networkTimeout: const Duration(seconds: 3),
    );
    managers.add(result);
    return result;
  }

  Future<OfflineDownload> sendPrefix(
    OfflineDownloadManager downloader,
    StreamController<List<int>> stream, {
    MusicTrack? track,
  }) async {
    await downloader.enqueue(track ?? _track());
    await _until(
      () => downloader.entries.any(
        (entry) => entry.status == OfflineDownloadStatus.downloading,
      ),
    );
    stream.add(_audio.sublist(0, _prefixBytes));
    await _until(
      () => downloader.entries.any(
        (entry) => entry.receivedBytes == _prefixBytes,
      ),
    );
    return downloader.entries.firstWhere(
      (entry) => entry.receivedBytes == _prefixBytes,
    );
  }

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('tuneberth-pause-');
    managers = [];
    barriers = [];
    bodies = [];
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

  test('paused is a distinct inactive, non-playable user intent', () {
    final entry = OfflineDownload(
      id: 'fixture',
      accountId: 'account-a',
      track: _track(),
      status: OfflineDownloadStatus.paused,
      filePath: '/unused/audio.flac',
    );
    expect(entry.isPaused, isTrue);
    expect(entry.isActive, isFalse);
    expect(entry.isComplete, isFalse);
  });

  test(
    'pause synchronously revokes a writer and durably checkpoints its prefix',
    () async {
      final stream = body();
      final downloader = manager(
        handle: (_) async => http.StreamedResponse(
          stream.stream,
          200,
          contentLength: _audio.length,
        ),
      );
      final entry = await sendPrefix(downloader, stream);
      final pausing = downloader.pause(entry.id);
      expect(downloader.entries.single.isPaused, isTrue);
      expect(downloader.entries.single.isActive, isFalse);
      await pausing;
      expect(downloader.hasActiveDownloads, isFalse);
      expect(downloader.entries.single.receivedBytes, _prefixBytes);
      expect(await File('${entry.filePath}.part').length(), _prefixBytes);
      final checkpoint = jsonDecode(
        await File('${entry.filePath}.part.resume.json').readAsString(),
      ) as Map;
      expect(checkpoint['received'], _prefixBytes);
      final saved = jsonDecode(
        await File(p.join(directory.path, 'manifest.json')).readAsString(),
      ) as Map;
      expect(((saved['entries'] as List).single as Map)['status'], 'paused');
      expect(downloader.completedTracks, isEmpty);
      expect(await downloader.resolveLocalSource(entry.localTrack), isNull);
      expect(await File(entry.filePath).exists(), isFalse);
    },
  );

  test('explicit resume reuses missing bytes with 206 and verifies the whole SHA-1', () async {
    final stream = body();
    final ranges = <String?>[];
    final downloader = manager(
      handle: (request) async {
        ranges.add(request.headers['range']);
        return ranges.length == 1
            ? http.StreamedResponse(
                stream.stream,
                200,
                contentLength: _audio.length,
              )
            : _suffix();
      },
    );
    final entry = await sendPrefix(downloader, stream);
    await downloader.pause(entry.id);
    await downloader.resume(entry.id);
    await downloader.waitForIdle();
    expect(ranges, [null, 'bytes=$_prefixBytes-']);
    expect(downloader.entries.single.isComplete, isTrue);
    expect(await File(entry.filePath).readAsBytes(), _audio);
    expect(
      downloader.entries.single.contentSha1,
      sha1.convert(_audio).toString(),
    );
  });

  test(
    'real local HTTP pause and resume transfers exactly one representation',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final responses = <HttpResponse>[];
      final ranges = <String?>[];
      var transferred = 0;
      final subscription = server.listen((request) async {
        final response = request.response;
        responses.add(response);
        ranges.add(request.headers.value(HttpHeaders.rangeHeader));
        response.bufferOutput = false;
        response.headers.contentType = ContentType.binary;
        response.headers.set(HttpHeaders.etagHeader, '"pause-v1"');
        if (ranges.length == 1) {
          response.contentLength = _audio.length;
          transferred += _prefixBytes;
          response.add(_audio.sublist(0, _prefixBytes));
          try {
            await response.flush();
          } on IOException {
            // The real client deliberately aborts the first response on pause.
          }
          return;
        }
        expect(request.headers.value(HttpHeaders.ifRangeHeader), '"pause-v1"');
        response.statusCode = HttpStatus.partialContent;
        response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes $_prefixBytes-${_audio.length - 1}/${_audio.length}',
        );
        response.contentLength = _audio.length - _prefixBytes;
        transferred += _audio.length - _prefixBytes;
        response.add(_audio.sublist(_prefixBytes));
        await response.close();
      });
      addTearDown(() async {
        for (final response in responses) {
          unawaited(response.close().catchError((Object _) => response));
        }
        await server.close(force: true);
        await subscription.cancel();
      });
      final downloader = OfflineDownloadManager(
        directory: directory,
        accountId: () => account,
        sessionEpoch: () => epoch,
        resolveSource: (track, _) async => PlaybackSource(
          trackId: track.id,
          uri: Uri.parse('http://127.0.0.1:${server.port}/audio'),
        ),
        clientFactory: () =>
            IOClient(HttpClient()..findProxy = (_) => 'DIRECT'),
        networkTimeout: const Duration(seconds: 3),
      );
      managers.add(downloader);
      await downloader.enqueue(_track());
      await _until(
        () => downloader.entries.single.receivedBytes == _prefixBytes,
      );
      final entry = downloader.entries.single;
      await downloader.pause(entry.id);
      expect(downloader.entries.single.isPaused, isTrue);
      await downloader.resume(entry.id);
      await downloader.waitForIdle();
      expect(ranges, [null, 'bytes=$_prefixBytes-']);
      expect(transferred, _audio.length);
      expect(await File(entry.filePath).readAsBytes(), _audio);
      expect(downloader.entries.single.isComplete, isTrue);
    },
  );

  test(
    'close and restart preserve paused intent without automatic network access',
    () async {
      final stream = body();
      final initial = manager(
        handle: (_) async => http.StreamedResponse(
          stream.stream,
          200,
          contentLength: _audio.length,
        ),
      );
      final entry = await sendPrefix(initial, stream);
      final pausing = initial.pause(entry.id);
      final closing = initial.close();
      await Future.wait([pausing, closing]);
      var requests = 0;
      final restored = manager(
        handle: (request) async {
          requests++;
          expect(request.headers['range'], 'bytes=$_prefixBytes-');
          return _suffix();
        },
      );
      await restored.initialize();
      await restored.waitForIdle();
      expect(restored.entries.single.isPaused, isTrue);
      expect(restored.entries.single.receivedBytes, _prefixBytes);
      expect(requests, 0);
      expect(restored.hasActiveDownloads, isFalse);
      await restored.resume(entry.id);
      await restored.waitForIdle();
      expect(requests, 1);
      expect(restored.entries.single.isComplete, isTrue);
    },
  );

  test(
    'enqueue, retry and bulk admission never implicitly resume a paused entry',
    () async {
      final stream = body();
      var requests = 0;
      final downloader = manager(
        handle: (_) async {
          requests++;
          return http.StreamedResponse(
            stream.stream,
            200,
            contentLength: _audio.length,
          );
        },
      );
      final entry = await sendPrefix(downloader, stream);
      await downloader.pause(entry.id);
      await downloader.enqueue(_track());
      await downloader.retry(entry.id);
      final batch = await downloader.enqueueBatch([_track()]);
      await downloader.waitForIdle();
      expect(batch.accepted, 0);
      expect(batch.skipped, 1);
      expect(batch.failed, 0);
      expect(requests, 1);
      expect(downloader.entries.single.isPaused, isTrue);
    },
  );

  test(
    'queued pause prevents resolution and other queued work can still finish',
    () async {
      final resolving = Completer<PlaybackSource>();
      final calls = <String>[];
      final downloader = manager(
        resolve: (track, _) async {
          calls.add(track.id);
          if (track.id == _track('first').id) return resolving.future;
          return _source(track);
        },
      );
      await downloader.enqueue(_track('first'));
      await _until(() => calls.isNotEmpty);
      await downloader.enqueue(_track('second'));
      final second = downloader.entryFor(_track('second'))!;
      final pausing = downloader.pause(second.id);
      expect(downloader.entryFor(_track('second'))!.isPaused, isTrue);
      await pausing;
      await downloader.cancel(downloader.entryFor(_track('first'))!.id);
      resolving.complete(_source(_track('first')));
      await downloader.waitForIdle();
      expect(calls, [_track('first').id]);
      await downloader.resume(second.id);
      await downloader.waitForIdle();
      expect(calls, [_track('first').id, _track('second').id]);
      expect(downloader.entryFor(_track('second'))!.isComplete, isTrue);
    },
  );

  test(
    'pause during queued notification revokes the run before it starts',
    () async {
      var resolutions = 0;
      final downloader = manager(
        resolve: (track, _) async {
          resolutions++;
          return _source(track);
        },
      );
      Future<void>? pausing;
      downloader.addListener(() {
        if (downloader.entries.isNotEmpty &&
            downloader.entries.single.status == OfflineDownloadStatus.queued &&
            pausing == null) {
          pausing = downloader.pause(downloader.entries.single.id);
        }
      });
      await downloader.enqueue(_track());
      await pausing;
      await downloader.waitForIdle();
      expect(resolutions, 0);
      expect(downloader.entries.single.isPaused, isTrue);
    },
  );

  test(
    'cancel wins while pause is waiting for actual stream cancellation',
    () async {
      final releaseCancel = gate();
      final stream = body(onCancel: () => releaseCancel.future);
      final downloader = manager(
        handle: (_) async => http.StreamedResponse(
          stream.stream,
          200,
          contentLength: _audio.length,
        ),
      );
      final entry = await sendPrefix(downloader, stream);
      var paused = false;
      final pausing = downloader.pause(entry.id).then((_) => paused = true);
      await Future<void>.delayed(Duration.zero);
      expect(paused, isFalse);
      final cancelling = downloader.cancel(entry.id);
      await _until(
        () =>
            downloader.entries.single.status == OfflineDownloadStatus.cancelled,
      );
      releaseCancel.complete();
      await Future.wait([pausing, cancelling]);
      expect(downloader.entries.single.status, OfflineDownloadStatus.cancelled);
      expect(downloader.completedTracks, isEmpty);
    },
  );

  test('logout and account change cancel paused intent and resume cannot restart it', () async {
    final stream = body();
    var requests = 0;
    final downloader = manager(
      handle: (_) async {
        requests++;
        return http.StreamedResponse(
          stream.stream,
          200,
          contentLength: _audio.length,
        );
      },
    );
    final entry = await sendPrefix(downloader, stream);
    final pausing = downloader.pause(entry.id);
    account = 'account-b';
    epoch++;
    downloader.cancelForSessionChange();
    await pausing;
    await downloader.resume(entry.id);
    expect(downloader.entries.single.status, OfflineDownloadStatus.cancelled);
    expect(requests, 1);
  });

  test(
    'a mismatched resume account cancels the paused job without network access',
    () async {
      final stream = body();
      var requests = 0;
      final downloader = manager(
        handle: (_) async {
          requests++;
          return http.StreamedResponse(
            stream.stream,
            200,
            contentLength: _audio.length,
          );
        },
      );
      final entry = await sendPrefix(downloader, stream);
      await downloader.pause(entry.id);
      account = 'account-b';
      epoch++;
      await expectLater(downloader.resume(entry.id), throwsStateError);
      expect(downloader.entries.single.status, OfflineDownloadStatus.cancelled);
      expect(requests, 1);
    },
  );

  test('resume reserves remaining storage again and leaves paused data on quota failure', () async {
    final stream = body();
    var requests = 0;
    final downloader = manager(
      quota: _audio.length,
      handle: (_) async {
        return ++requests == 1
            ? http.StreamedResponse(
                stream.stream,
                200,
                contentLength: _audio.length,
              )
            : _suffix();
      },
    );
    final entry = await sendPrefix(downloader, stream);
    await downloader.pause(entry.id);
    expect(downloader.storageCommittedBytes, _prefixBytes);
    await downloader.setStorageQuotaBytes(_prefixBytes);
    await expectLater(downloader.resume(entry.id), throwsStateError);
    expect(downloader.entries.single.isPaused, isTrue);
    expect(requests, 1);
    expect(await File('${entry.filePath}.part').length(), _prefixBytes);
    await downloader.setStorageQuotaBytes(_audio.length);
    await downloader.resume(entry.id);
    await downloader.waitForIdle();
    expect(requests, 2);
    expect(downloader.entries.single.isComplete, isTrue);
  });

  test(
    'a newer pause invalidates a resume waiting for the admission gate',
    () async {
      final stream = body();
      var requests = 0;
      final downloader = manager(
        handle: (_) async {
          requests++;
          return http.StreamedResponse(
            stream.stream,
            200,
            contentLength: _audio.length,
          );
        },
      );
      final entry = await sendPrefix(downloader, stream);
      await downloader.pause(entry.id);
      final entered = gate();
      final release = gate();
      final saving = downloader.setStorageQuotaBytes(
        _audio.length,
        persist: (_) async {
          entered.complete();
          await release.future;
        },
      );
      await entered.future;
      final resuming = downloader.resume(entry.id);
      final pausingAgain = downloader.pause(entry.id);
      release.complete();
      await Future.wait([saving, resuming, pausingAgain]);
      await downloader.waitForIdle();
      expect(downloader.entries.single.isPaused, isTrue);
      expect(requests, 1);
    },
  );

  test(
    'a queued resume keeps its captured account epoch across admission waits',
    () async {
      final stream = body();
      var requests = 0;
      final downloader = manager(
        handle: (_) async {
          requests++;
          return http.StreamedResponse(
            stream.stream,
            200,
            contentLength: _audio.length,
          );
        },
      );
      final entry = await sendPrefix(downloader, stream);
      await downloader.pause(entry.id);
      final entered = gate();
      final release = gate();
      final saving = downloader.setStorageQuotaBytes(
        _audio.length,
        persist: (_) async {
          entered.complete();
          await release.future;
        },
      );
      await entered.future;
      final rejected = expectLater(
        downloader.resume(entry.id),
        throwsStateError,
      );
      epoch++;
      release.complete();
      await saving;
      await rejected;
      expect(downloader.entries.single.status, OfflineDownloadStatus.cancelled);
      expect(requests, 1);
    },
  );

  test(
    'immediate concurrent resumes wait for the old writer and own one transfer',
    () async {
      final stream = body();
      var requests = 0;
      final downloader = manager(
        handle: (request) async {
          if (++requests == 1) {
            return http.StreamedResponse(
              stream.stream,
              200,
              contentLength: _audio.length,
            );
          }
          expect(request.headers['range'], 'bytes=$_prefixBytes-');
          return _suffix();
        },
      );
      final entry = await sendPrefix(downloader, stream);
      final pausing = downloader.pause(entry.id);
      final a = downloader.resume(entry.id);
      final b = downloader.resume(entry.id);
      await Future.wait([pausing, a, b]);
      await downloader.waitForIdle();
      expect(requests, 2);
      expect(downloader.entries.single.isComplete, isTrue);
      expect(await File(entry.filePath).readAsBytes(), _audio);
    },
  );

  test(
    'resume rechecks every paused byte and discards a corrupted prefix',
    () async {
      final stream = body();
      final ranges = <String?>[];
      final downloader = manager(
        handle: (request) async {
          ranges.add(request.headers['range']);
          return ranges.length == 1
              ? http.StreamedResponse(
                  stream.stream,
                  200,
                  contentLength: _audio.length,
                )
              : _full();
        },
      );
      final entry = await sendPrefix(downloader, stream);
      await downloader.pause(entry.id);
      final changed = _audio.sublist(0, _prefixBytes)..[100] ^= 1;
      await File('${entry.filePath}.part').writeAsBytes(changed);
      await downloader.resume(entry.id);
      await downloader.waitForIdle();
      expect(ranges, [null, null]);
      expect(downloader.entries.single.isComplete, isTrue);
      expect(await File(entry.filePath).readAsBytes(), _audio);
    },
  );

  test('a size-only partial without a strong entity validator stays paused but is discarded', () async {
    final stream = body();
    final ranges = <String?>[];
    final downloader = manager(
      handle: (request) async {
        ranges.add(request.headers['range']);
        return ranges.length == 1
            ? http.StreamedResponse(
                stream.stream,
                200,
                contentLength: _audio.length,
              )
            : _full();
      },
    );
    final entry = await sendPrefix(
      downloader,
      stream,
      track: _track().copyWith(sha1: ''),
    );
    await downloader.pause(entry.id);
    expect(downloader.entries.single.isPaused, isTrue);
    expect(downloader.entries.single.receivedBytes, 0);
    expect(await File('${entry.filePath}.part').exists(), isFalse);
    await downloader.resume(entry.id);
    await downloader.waitForIdle();
    expect(ranges, [null, null]);
    expect(downloader.entries.single.isComplete, isTrue);
  });

  test('pause at verification preserves the full checkpoint and resumes without HTTP', () async {
    var requests = 0;
    final downloader = manager(
      handle: (_) async {
        requests++;
        return _full();
      },
    );
    Future<void>? pausing;
    var didPause = false;
    downloader.addListener(() {
      if (!didPause &&
          downloader.entries.isNotEmpty &&
          downloader.entries.single.status == OfflineDownloadStatus.verifying) {
        didPause = true;
        pausing = downloader.pause(downloader.entries.single.id);
      }
    });
    await downloader.enqueue(_track());
    await _until(() => didPause);
    await pausing;
    final entry = downloader.entries.single;
    expect(entry.isPaused, isTrue);
    expect(entry.receivedBytes, _audio.length);
    expect(await downloader.resolveLocalSource(entry.localTrack), isNull);
    expect(await File(entry.filePath).exists(), isFalse);
    await downloader.resume(entry.id);
    await downloader.waitForIdle();
    expect(requests, 1);
    expect(downloader.entries.single.isComplete, isTrue);
    expect(await File(entry.filePath).readAsBytes(), _audio);
  });

  test(
    'pause revokes an in-flight completed catalog publish and survives restart',
    () async {
      final entered = gate();
      final release = gate();
      var requests = 0;
      var block = true;
      final downloader = manager(
        handle: (_) async {
          requests++;
          return _full();
        },
        sync: (tracks) async {
          if (tracks.isNotEmpty && block) {
            block = false;
            entered.complete();
            await release.future;
          }
        },
      );
      await downloader.enqueue(_track());
      await entered.future;
      final pending = downloader.entries.single;
      expect(pending.status, OfflineDownloadStatus.verifying);
      var settled = false;
      final pausing = downloader.pause(pending.id).then((_) => settled = true);
      expect(downloader.entries.single.isPaused, isTrue);
      expect(downloader.completedTracks, isEmpty);
      expect(await downloader.resolveLocalSource(pending.localTrack), isNull);
      await Future<void>.delayed(Duration.zero);
      expect(settled, isFalse);
      release.complete();
      await pausing;
      await downloader.waitForIdle();
      expect(downloader.entries.single.isPaused, isTrue);
      expect(
        downloader.entries.single.contentSha1,
        sha1.convert(_audio).toString(),
      );
      expect(await File(pending.filePath).readAsBytes(), _audio);
      await downloader.close();
      final restored = manager(
        handle: (_) async {
          requests++;
          return _full();
        },
      );
      await restored.initialize();
      await restored.waitForIdle();
      expect(restored.entries.single.isPaused, isTrue);
      expect(restored.entries.single.receivedBytes, _audio.length);
      expect(requests, 1);
      expect(await restored.resolveLocalSource(pending.localTrack), isNull);
      await restored.resume(pending.id);
      await restored.waitForIdle();
      expect(restored.entries.single.isComplete, isTrue);
      expect(requests, 1);
    },
  );

  for (final bulk in [false, true]) {
    test(
      'pause revokes an in-flight ${bulk ? 'bulk' : 'single'} catalog-only repair',
      () async {
        final entered = gate();
        final release = gate();
        var requests = 0;
        var phase = 0;
        final downloader = manager(
          handle: (_) async {
            requests++;
            return _full();
          },
          sync: (tracks) async {
            if (tracks.isEmpty) return;
            if (phase == 0) throw StateError('catalog unavailable');
            if (phase == 1) {
              if (!entered.isCompleted) entered.complete();
              await release.future;
            }
          },
        );
        await downloader.enqueue(_track());
        await downloader.waitForIdle();
        final entry = downloader.entries.single;
        expect(entry.status, OfflineDownloadStatus.failed);
        expect(entry.contentSha1, isNotEmpty);
        phase = 1;
        Future<OfflineEnqueueBatchResult>? batch;
        Future<void>? single;
        if (bulk) {
          batch = downloader.enqueueBatch([_track()]);
        } else {
          single = downloader.retry(entry.id);
        }
        await entered.future;
        final pausing = downloader.pause(entry.id);
        expect(downloader.entries.single.isPaused, isTrue);
        release.complete();
        await pausing;
        if (batch != null) {
          final result = await batch;
          expect(result.accepted, 0);
          expect(result.failed, 1);
        }
        await single;
        await downloader.waitForIdle();
        expect(downloader.entries.single.isPaused, isTrue);
        expect(downloader.completedTracks, isEmpty);
        expect(await downloader.resolveLocalSource(entry.localTrack), isNull);
        phase = 2;
        await downloader.resume(entry.id);
        await downloader.waitForIdle();
        expect(downloader.entries.single.isComplete, isTrue);
        expect(requests, 1);
      },
    );
  }

  test('pause after atomic promotion retains verified bytes for catalog-only resume', () async {
    final overrides = _PromotionOverrides();
    addTearDown(() {
      if (!overrides.release.isCompleted) overrides.release.complete();
    });
    await IOOverrides.runWithIOOverrides(() async {
      var requests = 0;
      final downloader = manager(
        handle: (_) async {
          requests++;
          return _full();
        },
      );
      await downloader.initialize();
      overrides.armed = true;
      await downloader.enqueue(_track());
      await overrides.entered.future;
      final entry = downloader.entries.single;
      expect(await File(entry.filePath).exists(), isTrue);
      final pausing = downloader.pause(entry.id);
      overrides.release.complete();
      await pausing;
      expect(downloader.entries.single.isPaused, isTrue);
      expect(
        downloader.entries.single.contentSha1,
        sha1.convert(_audio).toString(),
      );
      expect(await downloader.resolveLocalSource(entry.localTrack), isNull);
      await downloader.resume(entry.id);
      await downloader.waitForIdle();
      expect(downloader.entries.single.isComplete, isTrue);
      expect(requests, 1);
      expect(await File(entry.filePath).readAsBytes(), _audio);
    }, overrides);
  });

  for (final bulk in [false, true]) {
    test(
      'pause during a ${bulk ? 'bulk' : 'single'} admission manifest commit keeps paused ownership',
      () async {
        final overrides = _ManifestOverrides();
        addTearDown(() {
          if (!overrides.release.isCompleted) overrides.release.complete();
        });
        await IOOverrides.runWithIOOverrides(() async {
          var requests = 0;
          final downloader = manager(
            resolve: (track, _) async {
              requests++;
              return _source(track);
            },
          );
          await downloader.initialize();
          overrides.armed = true;
          Future<OfflineEnqueueBatchResult>? batch;
          Future<void>? rejected;
          if (bulk) {
            batch = downloader.enqueueBatch([_track()]);
          } else {
            rejected = expectLater(
              downloader.enqueue(_track()),
              throwsStateError,
            );
          }
          await overrides.entered.future;
          final entry = downloader.entries.single;
          final pausing = downloader.pause(entry.id);
          expect(downloader.entries.single.isPaused, isTrue);
          overrides.release.complete();
          await pausing;
          if (batch != null) {
            final result = await batch;
            expect(result.accepted, 0);
            expect(result.failed, 1);
          }
          await rejected;
          await downloader.waitForIdle();
          expect(downloader.entries.single.isPaused, isTrue);
          expect(requests, 0);
        }, overrides);
      },
    );
  }

  test('a pause in the retry-to-enqueue microtask gap supersedes an earlier resume', () async {
    final stream = body();
    var requests = 0;
    final downloader = manager(
      handle: (_) async {
        requests++;
        return requests == 1
            ? http.StreamedResponse(
                stream.stream,
                200,
                contentLength: _audio.length,
              )
            : _suffix();
      },
    );
    final entry = await sendPrefix(downloader, stream);
    await downloader.pause(entry.id);
    final resuming = downloader.resume(entry.id);
    final marked = gate();
    Future<void>? pausingAgain;
    // resume enters _retry on the first queued continuation. Its initialize
    // await resumes before this inner microtask, while _enqueue's own initialize
    // await resumes after it. The newer pause must survive that second yield.
    scheduleMicrotask(
      () => scheduleMicrotask(() {
        pausingAgain = downloader.pause(entry.id);
        marked.complete();
      }),
    );
    await marked.future;
    await resuming;
    await pausingAgain;
    await downloader.waitForIdle();
    expect(downloader.entries.single.isPaused, isTrue);
    expect(requests, 1);
  });

  test('failure cleanup re-reads a later cancel after asynchronous checkpoint inspection', () async {
    final overrides = _CheckpointReadOverrides();
    addTearDown(() {
      if (!overrides.release.isCompleted) overrides.release.complete();
    });
    await IOOverrides.runWithIOOverrides(() async {
      final stream = body();
      final downloader = manager(
        handle: (_) async => http.StreamedResponse(
          stream.stream,
          200,
          contentLength: _audio.length,
        ),
      );
      final entry = await sendPrefix(downloader, stream);
      overrides.armed = true;
      final pausing = downloader.pause(entry.id);
      await overrides.entered.future;
      final cancelling = downloader.cancel(entry.id);
      await _until(
        () =>
            downloader.entries.single.status == OfflineDownloadStatus.cancelled,
      );
      overrides.release.complete();
      await Future.wait([pausing, cancelling]);
      expect(downloader.entries.single.status, OfflineDownloadStatus.cancelled);
      expect(downloader.completedTracks, isEmpty);
    }, overrides);
  });

  for (final waitingOther in [false, true]) {
    test(
      'catalog-only resume rechecks its epoch ${waitingOther ? 'behind another completion' : 'after catalog publication'}',
      () async {
        final entered = gate();
        final release = gate();
        var initialFailure = true;
        var block = '';
        var requests = 0;
        final downloader = manager(
          handle: (_) async {
            requests++;
            return _full();
          },
          sync: (tracks) async {
            if (tracks.isEmpty) return;
            if (initialFailure) throw StateError('initial catalog failure');
            if (block.isNotEmpty &&
                tracks.any((track) => track.sourceId == block)) {
              if (!entered.isCompleted) entered.complete();
              await release.future;
            }
          },
        );
        await downloader.enqueue(_track('a'));
        await downloader.waitForIdle();
        final entry = downloader.entries.single;
        expect(entry.status, OfflineDownloadStatus.failed);
        expect(entry.contentSha1, isNotEmpty);
        initialFailure = false;
        await downloader.pause(entry.id);
        if (waitingOther) {
          block = 'b';
          await downloader.enqueue(_track('b'));
          await entered.future;
          final observation = _HashObservationOverrides(entry.filePath);
          await IOOverrides.runWithIOOverrides(() async {
            final resuming = downloader.resume(entry.id);
            await observation.hashed.future;
            // Let the hash caller enqueue A behind B's completion before the
            // account epoch changes; no session listener cancels it for this test.
            await Future<void>.delayed(Duration.zero);
            epoch++;
            release.complete();
            await resuming;
          }, observation);
        } else {
          block = 'a';
          final resuming = downloader.resume(entry.id);
          await entered.future;
          epoch++;
          release.complete();
          await resuming;
        }
        await downloader.waitForIdle();
        expect(
          downloader.entries.firstWhere((value) => value.id == entry.id).status,
          OfflineDownloadStatus.cancelled,
        );
        expect(await File(entry.filePath).readAsBytes(), _audio);
        expect(downloader.completedTracks, isEmpty);
        expect(requests, waitingOther ? 2 : 1);
      },
    );
  }

  test(
    'remove deletes paused bytes and checkpoints and cannot revive the entry',
    () async {
      final stream = body();
      final downloader = manager(
        handle: (_) async => http.StreamedResponse(
          stream.stream,
          200,
          contentLength: _audio.length,
        ),
      );
      final entry = await sendPrefix(downloader, stream);
      final pausing = downloader.pause(entry.id);
      final removing = downloader.remove(entry.id);
      await Future.wait([pausing, removing]);
      await downloader.waitForIdle();
      expect(downloader.entries, isEmpty);
      expect(await File('${entry.filePath}.part').exists(), isFalse);
      expect(
        await File('${entry.filePath}.part.resume.json').exists(),
        isFalse,
      );
      expect(await File(entry.filePath).exists(), isFalse);
    },
  );
}
