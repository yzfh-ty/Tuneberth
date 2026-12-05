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
import 'package:tuneberth/features/offline/data/offline_partial_file.dart';
import 'package:tuneberth/features/offline/domain/offline_download.dart';
import 'package:tuneberth/features/playback/domain/playback_source.dart';

final _audio = List<int>.generate(8192, (index) => (index * 7) % 251);
const _prefixLength = 1024;

MusicTrack _track({bool withHash = true}) => MusicTrack(
  id: '115:resume',
  sourceId: 'resume',
  sourceType: MusicSourceType.cloud115,
  title: '断点续传',
  extension: 'flac',
  fileSize: _audio.length,
  sha1: withHash ? sha1.convert(_audio).toString() : '',
  modifiedAt: 123,
);

PlaybackSource _source(MusicTrack track, {bool refreshed = false}) =>
    PlaybackSource(
      trackId: track.id,
      uri: Uri.https('resume.invalid', refreshed ? '/new-token' : '/old-token'),
      headers: {
        'User-Agent': refreshed ? 'bound-new-agent' : 'bound-old-agent',
        'Authorization': 'secret-must-not-persist',
      },
    );

http.StreamedResponse _interrupted({
  Map<String, String> headers = const {},
  int prefix = _prefixLength,
}) => http.StreamedResponse(
  Stream<List<int>>.multi((controller) {
    controller.add(_audio.sublist(0, prefix));
    controller.addError(const SocketException('injected connection loss'));
    controller.close();
  }),
  200,
  contentLength: _audio.length,
  headers: headers,
);

http.StreamedResponse _suffix({
  int start = _prefixLength,
  int? end,
  Map<String, String> headers = const {},
}) {
  final stop = end ?? _audio.length - 1;
  return http.StreamedResponse(
    Stream.value(_audio.sublist(start, stop + 1)),
    206,
    contentLength: stop - start + 1,
    headers: {
      'content-range': 'bytes $start-$stop/${_audio.length}',
      ...headers,
    },
  );
}

Future<void> _until(bool Function() condition) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) fail('Download state did not settle');
    await Future<void>.delayed(const Duration(milliseconds: 2));
  }
}

void main() {
  late Directory directory;
  late List<OfflineDownloadManager> managers;
  var account = 'account-a';
  var epoch = 0;

  OfflineDownloadManager manager(
    Future<http.StreamedResponse> Function(http.BaseRequest) handle, {
    Future<PlaybackSource> Function(MusicTrack, bool)? resolve,
  }) {
    final result = OfflineDownloadManager(
      directory: directory,
      accountId: () => account,
      sessionEpoch: () => epoch,
      resolveSource: resolve ?? (track, _) async => _source(track),
      clientFactory: () =>
          MockClient.streaming((request, _) => handle(request)),
      networkTimeout: const Duration(seconds: 2),
    );
    managers.add(result);
    return result;
  }

  Future<OfflineDownload> seed(
    OfflineDownloadManager downloader, {
    MusicTrack? track,
    int received = _prefixLength,
  }) async {
    await downloader.enqueue(track ?? _track());
    await downloader.waitForIdle();
    final entry = downloader.entries.single;
    expect(entry.status, OfflineDownloadStatus.failed);
    expect(entry.receivedBytes, received);
    expect(downloader.completedTracks, isEmpty);
    expect(await File(entry.filePath).exists(), isFalse);
    return entry;
  }

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('tuneberth-resume-');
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

  test(
    'retry sends only missing bytes and verifies the combined full SHA-1',
    () async {
      final ranges = <String?>[];
      var transferred = 0;
      final downloader = manager((request) async {
        ranges.add(request.headers['range']);
        if (ranges.length == 1) {
          transferred += _prefixLength;
          return _interrupted();
        }
        expect(request.headers['if-range'], isNull);
        expect(request.headers['accept-encoding'], 'identity');
        transferred += _audio.length - _prefixLength;
        return _suffix();
      });
      final entry = await seed(downloader);
      expect(await downloader.resolveLocalSource(entry.localTrack), isNull);
      await downloader.retry(entry.id);
      await downloader.waitForIdle();
      expect(ranges, [null, 'bytes=$_prefixLength-']);
      expect(transferred, _audio.length);
      expect(await File(entry.filePath).readAsBytes(), _audio);
      expect(
        downloader.entries.single.contentSha1,
        sha1.convert(_audio).toString(),
      );
      expect(downloader.entries.single.isComplete, isTrue);
      expect(await File('${entry.filePath}.part').exists(), isFalse);
      expect(
        await File('${entry.filePath}.part.resume.json').exists(),
        isFalse,
      );
    },
  );

  for (final useDate in [false, true]) {
    test(
      'If-Range uses a confirmed ${useDate ? 'strong date' : 'strong ETag'} without library SHA-1',
      () async {
        final headers = useDate
            ? {
                'last-modified': 'Wed, 02 Dec 2026 10:00:00 GMT',
                'date': 'Wed, 02 Dec 2026 10:02:00 GMT',
              }
            : {'etag': '"version-one"'};
        var requests = 0;
        final downloader = manager((request) async {
          if (++requests == 1) return _interrupted(headers: headers);
          expect(request.headers['range'], 'bytes=$_prefixLength-');
          expect(
            request.headers['if-range'],
            useDate ? headers['last-modified'] : headers['etag'],
          );
          return _suffix(headers: headers);
        });
        final entry = await seed(downloader, track: _track(withHash: false));
        await downloader.retry(entry.id);
        await downloader.waitForIdle();
        expect(downloader.entries.single.isComplete, isTrue);
        expect(await File(entry.filePath).readAsBytes(), _audio);
      },
    );
  }

  for (final headers in [
    <String, String>{},
    {'etag': 'W/"weak"'},
    {'last-modified': 'Wed, 02 Dec 2026 10:00:00 GMT'},
    {
      'last-modified': 'Wed, 02 Dec 2026 10:00:00 GMT',
      'date': 'Wed, 02 Dec 2026 10:00:30 GMT',
    },
  ]) {
    test('an unvalidated size-only partial is discarded: $headers', () async {
      var requests = 0;
      final downloader = manager((request) async {
        if (++requests == 1) return _interrupted(headers: headers);
        expect(request.headers['range'], isNull);
        return http.StreamedResponse(Stream.value(_audio), 200);
      });
      final entry = await seed(
        downloader,
        track: _track(withHash: false),
        received: 0,
      );
      expect(await File('${entry.filePath}.part').exists(), isFalse);
      await downloader.retry(entry.id);
      await downloader.waitForIdle();
      expect(downloader.entries.single.isComplete, isTrue);
    });
  }

  test(
    '200 fallback truncates the old partial before writing full body',
    () async {
      var requests = 0;
      final downloader = manager((request) async {
        if (++requests == 1) return _interrupted(headers: {'etag': '"old"'});
        expect(request.headers['range'], 'bytes=$_prefixLength-');
        expect(request.headers['if-range'], '"old"');
        return http.StreamedResponse(
          Stream.value(_audio),
          200,
          contentLength: _audio.length,
          headers: {'etag': '"new"'},
        );
      });
      final entry = await seed(downloader);
      await downloader.retry(entry.id);
      await downloader.waitForIdle();
      expect(downloader.entries.single.isComplete, isTrue);
      expect(await File(entry.filePath).readAsBytes(), _audio);
      expect(requests, 2);
    },
  );

  test(
    'changed ETag on 206 never splices bytes and refreshes a full request once',
    () async {
      var requests = 0;
      final refreshes = <bool>[];
      final downloader = manager(
        (request) async {
          switch (++requests) {
            case 1:
              return _interrupted(headers: {'etag': '"old"'});
            case 2:
              expect(request.headers['if-range'], '"old"');
              return _suffix(headers: {'etag': '"changed"'});
            default:
              expect(request.headers['range'], isNull);
              return http.StreamedResponse(Stream.value(_audio), 200);
          }
        },
        resolve: (track, refreshed) async {
          refreshes.add(refreshed);
          return _source(track, refreshed: refreshed);
        },
      );
      final entry = await seed(downloader);
      await downloader.retry(entry.id);
      await downloader.waitForIdle();
      expect(refreshes, [false, false, true]);
      expect(requests, 3);
      expect(await File(entry.filePath).readAsBytes(), _audio);
    },
  );

  for (final variant in [
    'wrong-start',
    'wrong-total',
    'wrong-length',
    'unknown-total',
    'gzip',
  ]) {
    test('rejects $variant resumed response without appending it', () async {
      var requests = 0;
      final downloader = manager((request) async {
        if (++requests == 1) return _interrupted();
        final total = variant == 'wrong-total'
            ? _audio.length + 1
            : _audio.length;
        return http.StreamedResponse(
          Stream.value(_audio.sublist(_prefixLength)),
          206,
          contentLength:
              _audio.length -
              _prefixLength +
              (variant == 'wrong-length' ? 1 : 0),
          headers: {
            'content-range': variant == 'unknown-total'
                ? 'bytes $_prefixLength-${_audio.length - 1}/*'
                : 'bytes ${variant == 'wrong-start' ? _prefixLength + 1 : _prefixLength}-${_audio.length - 1}/$total',
            if (variant == 'gzip') 'content-encoding': 'gzip',
          },
        );
      });
      final entry = await seed(downloader);
      await downloader.retry(entry.id);
      await downloader.waitForIdle();
      expect(downloader.entries.single.status, OfflineDownloadStatus.failed);
      expect(downloader.entries.single.receivedBytes, _prefixLength);
      expect(await File('${entry.filePath}.part').length(), _prefixLength);
      expect(await File(entry.filePath).exists(), isFalse);
    });
  }

  test(
    'segmented 206 responses keep advancing the same validated prefix',
    () async {
      final ranges = <String?>[];
      final downloader = manager((request) async {
        ranges.add(request.headers['range']);
        if (ranges.length == 1) return _interrupted();
        if (ranges.length == 2) return _suffix(end: 4095);
        expect(request.headers['range'], 'bytes=4096-');
        return _suffix(start: 4096);
      });
      final entry = await seed(downloader);
      await downloader.retry(entry.id);
      await downloader.waitForIdle();
      expect(ranges, [null, 'bytes=1024-', 'bytes=4096-']);
      expect(await File(entry.filePath).readAsBytes(), _audio);
      expect(downloader.entries.single.isComplete, isTrue);
    },
  );

  test(
    '401 refresh retains Range and only replaces URL-bound request headers',
    () async {
      var requests = 0;
      final refreshes = <bool>[];
      final downloader = manager(
        (request) async {
          if (++requests == 1) return _interrupted(headers: {'etag': '"one"'});
          expect(request.headers['range'], 'bytes=1024-');
          expect(request.headers['if-range'], '"one"');
          if (requests == 2) {
            return http.StreamedResponse(const Stream.empty(), 401);
          }
          expect(request.url.path, '/new-token');
          expect(request.headers['user-agent'], 'bound-new-agent');
          return _suffix(headers: {'etag': '"one"'});
        },
        resolve: (track, refreshed) async {
          refreshes.add(refreshed);
          return _source(track, refreshed: refreshed);
        },
      );
      final entry = await seed(downloader);
      await downloader.retry(entry.id);
      await downloader.waitForIdle();
      expect(refreshes, [false, false, true]);
      expect(downloader.entries.single.isComplete, isTrue);
    },
  );

  test(
    'repeated 403 stops after one refresh and keeps the resumable prefix',
    () async {
      var requests = 0;
      final downloader = manager((request) async {
        if (++requests == 1) return _interrupted();
        return http.StreamedResponse(const Stream.empty(), 403);
      });
      final entry = await seed(downloader);
      await downloader.retry(entry.id);
      await downloader.waitForIdle();
      expect(requests, 3);
      expect(downloader.entries.single.status, OfflineDownloadStatus.failed);
      expect(downloader.entries.single.receivedBytes, _prefixLength);
      expect(await File('${entry.filePath}.part').length(), _prefixLength);
    },
  );

  test('restart restores failed progress without issuing a request', () async {
    final first = manager((_) async => _interrupted());
    final entry = await seed(first);
    await first.close();
    var requests = 0;
    final restored = manager((request) async {
      requests++;
      expect(request.headers['range'], 'bytes=1024-');
      return _suffix();
    });
    await restored.initialize();
    expect(requests, 0);
    expect(restored.entries.single.receivedBytes, _prefixLength);
    expect(restored.entries.single.status, OfflineDownloadStatus.failed);
    expect(restored.completedTracks, isEmpty);
    final sidecar = await File('${entry.filePath}.part.resume.json')
        .readAsString();
    expect(sidecar, isNot(contains('secret')));
    expect(sidecar, isNot(contains('resume.invalid')));
    await restored.retry(entry.id);
    await restored.waitForIdle();
    expect(requests, 1);
    expect(restored.entries.single.isComplete, isTrue);
  });

  for (final corruption in ['same-size', 'uncheckpointed-tail', 'foreign-id']) {
    test('restart safely handles $corruption partial data', () async {
      final first = manager((_) async => _interrupted());
      final entry = await seed(first);
      await first.close();
      final part = File('${entry.filePath}.part');
      if (corruption == 'same-size') {
        await part.writeAsBytes(List.filled(_prefixLength, 99));
      } else if (corruption == 'uncheckpointed-tail') {
        await part.writeAsBytes([8, 9, 10], mode: FileMode.append);
      } else {
        final sidecar = File('${part.path}.resume.json');
        final data = jsonDecode(await sidecar.readAsString()) as Map;
        data['id'] = '0' * 64;
        await sidecar.writeAsString(jsonEncode(data));
      }
      final restored = manager((request) async {
        if (corruption == 'uncheckpointed-tail') {
          expect(request.headers['range'], 'bytes=1024-');
          return _suffix();
        }
        expect(request.headers['range'], isNull);
        return http.StreamedResponse(Stream.value(_audio), 200);
      });
      await restored.initialize();
      await restored.retry(entry.id);
      await restored.waitForIdle();
      expect(await File(entry.filePath).readAsBytes(), _audio);
      expect(restored.entries.single.isComplete, isTrue);
    });
  }

  test('fully checkpointed failed response verifies locally instead of downloading again', () async {
    var requests = 0;
    final downloader = manager((_) async {
      requests++;
      return _interrupted(prefix: _audio.length);
    });
    final entry = await seed(downloader, received: _audio.length);
    await downloader.retry(entry.id);
    await downloader.waitForIdle();
    expect(requests, 1);
    expect(downloader.entries.single.isComplete, isTrue);
    expect(await File(entry.filePath).readAsBytes(), _audio);
  });

  test(
    'real HTTP cancel then retry transfers only the missing suffix',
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
        if (ranges.length == 1) {
          response.contentLength = _audio.length;
          transferred += _prefixLength;
          response.add(_audio.sublist(0, _prefixLength));
          try {
            await response.flush();
          } on IOException {
            // The client deliberately aborts this incomplete first response.
          }
          return;
        }
        response.statusCode = HttpStatus.partialContent;
        response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes $_prefixLength-${_audio.length - 1}/${_audio.length}',
        );
        response.contentLength = _audio.length - _prefixLength;
        transferred += _audio.length - _prefixLength;
        response.add(_audio.sublist(_prefixLength));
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
        networkTimeout: const Duration(seconds: 2),
      );
      managers.add(downloader);
      await downloader.enqueue(_track());
      await _until(
        () => downloader.entries.single.receivedBytes == _prefixLength,
      );
      final entry = downloader.entries.single;
      await downloader.cancel(entry.id);
      await downloader.retry(entry.id);
      await downloader.waitForIdle();
      expect(ranges, [null, 'bytes=1024-']);
      expect(transferred, _audio.length);
      expect(downloader.entries.single.isComplete, isTrue);
      expect(await File(entry.filePath).readAsBytes(), _audio);
    },
  );

  test(
    'cancel and immediate retry wait for old writer, then resume exactly once',
    () async {
      final firstBody = StreamController<List<int>>();
      addTearDown(firstBody.close);
      var requests = 0;
      final downloader = manager((request) async {
        if (++requests == 1) {
          return http.StreamedResponse(
            firstBody.stream,
            200,
            contentLength: _audio.length,
          );
        }
        expect(request.headers['range'], 'bytes=1024-');
        return _suffix();
      });
      await downloader.enqueue(_track());
      await _until(
        () =>
            downloader.entries.single.status ==
            OfflineDownloadStatus.downloading,
      );
      firstBody.add(_audio.sublist(0, _prefixLength));
      await _until(
        () => downloader.entries.single.receivedBytes == _prefixLength,
      );
      final entry = downloader.entries.single;
      final cancel = downloader.cancel(entry.id);
      final retry = downloader.retry(entry.id);
      await cancel;
      await retry;
      await downloader.waitForIdle();
      expect(requests, 2);
      expect(downloader.entries.single.isComplete, isTrue);
      expect(await File(entry.filePath).readAsBytes(), _audio);
    },
  );

  test('another account cannot reuse a partial, but a renewed same-account session can', () async {
    var requests = 0;
    final downloader = manager((request) async {
      if (++requests == 1) return _interrupted();
      expect(request.headers['range'], 'bytes=1024-');
      return _suffix();
    });
    final entry = await seed(downloader);
    account = 'account-b';
    epoch++;
    await expectLater(downloader.retry(entry.id), throwsStateError);
    expect(requests, 1);
    account = 'account-a';
    epoch++;
    await downloader.retry(entry.id);
    await downloader.waitForIdle();
    expect(requests, 2);
    expect(downloader.entries.single.isComplete, isTrue);
  });

  test('remove deletes resumable bytes and both checkpoint paths', () async {
    final downloader = manager((_) async => _interrupted());
    final entry = await seed(downloader);
    await downloader.remove(entry.id);
    expect(downloader.entries, isEmpty);
    expect(await File('${entry.filePath}.part').exists(), isFalse);
    expect(await File('${entry.filePath}.part.resume.json').exists(), isFalse);
    expect(
      await File('${entry.filePath}.part.resume.json.tmp').exists(),
      isFalse,
    );
  });

  test(
    'block checkpoints preserve a flushed prefix across an interrupted tail',
    () async {
      final part = File(p.join(directory.path, 'block.part'));
      final block = List<int>.generate(
        OfflinePartialFile.blockBytes,
        (i) => i % 251,
      );
      OfflinePartialFile partial() => OfflinePartialFile(
        part: part,
        identity: 'a' * 64,
        expectedSize: block.length + 123,
        hasExpectedSha1: true,
        maximumBytes: 16 * 1024 * 1024,
      );
      final first = partial();
      await first.begin(
        total: block.length + 123,
        entityValidator: null,
        append: false,
      );
      await first.append(block, checkCurrent: () {});
      await first.finish();
      await part.writeAsBytes([1, 2, 3], mode: FileMode.append);
      final resumed = partial();
      var reused = 0;
      await resumed.restore(
        checkCurrent: () {},
        onPrefixBytes: (chunk) => reused += chunk.length,
      );
      expect(reused, block.length);
      expect(resumed.receivedBytes, block.length);
      await resumed.begin(
        total: block.length + 123,
        entityValidator: null,
        append: true,
      );
      expect(await part.length(), block.length);
      await resumed.close(preserve: true);
    },
  );

  test(
    'strict range parser and validator reject malformed protocol values',
    () {
      for (final value in [
        null,
        'bytes 1-0/2',
        'bytes 1-2/2',
        'bytes 1-2/*',
        'items 1-2/3',
        'bytes 1-2/3\r\nX: bad',
      ]) {
        expect(OfflineResponseRange.tryParse(value), isNull);
      }
      expect(OfflineResponseRange.tryParse('bytes 1-2/3')!.length, 2);
      expect(OfflineResumeValidator.fromHeaders({'etag': 'W/"weak"'}), isNull);
      expect(
        OfflineResumeValidator.fromHeaders({'etag': '"bad\r\nvalue"'}),
        isNull,
      );
    },
  );
}
