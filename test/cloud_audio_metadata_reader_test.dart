import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:tuneberth/core/auth/auth_session.dart';
import 'package:tuneberth/core/auth/auth_tokens.dart';
import 'package:tuneberth/core/auth/token_store.dart';
import 'package:tuneberth/core/network/bounded_range_reader.dart';
import 'package:tuneberth/core/network/open115_client.dart';
import 'package:tuneberth/core/network/open115_gateway.dart';
import 'package:tuneberth/features/library/data/cloud_audio_metadata_reader.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/playback/domain/playback_source.dart';

const _largeSize = 128 * 1024 * 1024;
final _png = Uint8List.fromList([
  0x89,
  0x50,
  0x4e,
  0x47,
  0x0d,
  0x0a,
  0x1a,
  0x0a,
]);

class _RangeClient extends http.BaseClient {
  _RangeClient(this.segments);

  final Map<int, Uint8List> segments;
  final int size = _largeSize;
  final requests = <http.BaseRequest>[];
  int receivedBytes = 0;
  bool ignoreRange = false;
  bool invalidContentRange = false;
  bool expireOnce = false;
  void Function()? onResponse;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    requests.add(request);
    if (expireOnce) {
      expireOnce = false;
      return http.StreamedResponse(const Stream.empty(), 403);
    }
    if (ignoreRange) {
      // An ignored Range must be rejected without consuming any of this body.
      return http.StreamedResponse(
        Stream<List<int>>.multi((controller) {
          receivedBytes += 1024 * 1024;
          controller.add(Uint8List(1024 * 1024));
          controller.close();
        }),
        200,
        contentLength: size,
      );
    }
    final match = RegExp(r'^bytes=(\d+)-(\d+)$')
        .firstMatch(request.headers['Range'] ?? request.headers['range'] ?? '');
    if (match == null) throw StateError('Missing bounded Range');
    final start = int.parse(match[1]!);
    final end = math.min(int.parse(match[2]!), size - 1);
    final bytes = Uint8List(end - start + 1);
    for (final segment in segments.entries) {
      final overlapStart = math.max(start, segment.key);
      final overlapEnd = math.min(end + 1, segment.key + segment.value.length);
      if (overlapEnd > overlapStart) {
        bytes.setRange(
          overlapStart - start,
          overlapEnd - start,
          segment.value,
          overlapStart - segment.key,
        );
      }
    }
    receivedBytes += bytes.length;
    onResponse?.call();
    return http.StreamedResponse(
      Stream.value(bytes),
      206,
      contentLength: bytes.length,
      headers: {
        'content-range': invalidContentRange
            ? 'bytes 1-$end/$size'
            : 'bytes $start-$end/$size',
      },
    );
  }
}

class _CallbackClient extends http.BaseClient {
  _CallbackClient(this.onSend);

  final Future<http.StreamedResponse> Function(http.BaseRequest request) onSend;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) =>
      onSend(request);
}

MusicTrack _track({
  String extension = 'flac',
  String sha1 = 'source-sha1',
  int modifiedAt = 100,
}) => MusicTrack(
  id: '115:cloud-file',
  sourceId: 'cloud-file',
  sourceType: MusicSourceType.cloud115,
  title: 'Filename fallback',
  extension: extension,
  fileName: 'fallback.$extension',
  fileSize: _largeSize,
  sha1: sha1,
  modifiedAt: modifiedAt,
  pickCode: 'pick-code',
  duration: const Duration(minutes: 4),
);

PlaybackSource _source([String suffix = 'first']) => PlaybackSource(
  trackId: '115:cloud-file',
  uri: Uri.parse('https://cdn.example/audio?token=PRIVATE-$suffix'),
  headers: const {'User-Agent': 'Bound-115-UA', 'X-Test': 'preserved'},
);

void main() {
  late Directory cache;

  setUp(() async {
    cache = await Directory.systemTemp.createTemp('tuneberth-cloud-metadata-');
  });
  tearDown(() async {
    await cache.delete(recursive: true);
  });

  test(
    'FLAC tags, cover, and embedded lyrics use bounded UA-bound ranges',
    () async {
      final httpClient = _RangeClient({0: _flac()});
      final reader = CloudAudioMetadataReader(
        cacheDirectory: cache,
        httpClient: httpClient,
      );
      addTearDown(reader.dispose);
      final track = await reader.enrich(
        _track(),
        cacheScope: 'account:one',
        resolveSource: (_) async => _source(),
      );

      expect(track.metadataLoaded, isTrue);
      expect(track.title, 'Cloud title');
      expect(track.artist, 'Cloud artist');
      expect(track.album, 'Cloud album');
      expect(track.albumArtist, 'Album artist');
      expect(track.lyrics, '[00:01.00]Cloud lyric');
      expect(track.duration, const Duration(seconds: 10));
      expect(track.sampleRate, 44100);
      expect(track.coverPath, isNotEmpty);
      expect(await File(track.coverPath).readAsBytes(), _png);
      expect(track.artwork?.scheme, 'file');
      expect(httpClient.receivedBytes, lessThan(256 * 1024));
      expect(httpClient.requests.length, lessThan(10));
      for (final request in httpClient.requests) {
        expect(request.headers['User-Agent'], 'Bound-115-UA');
        expect(request.headers['X-Test'], 'preserved');
        expect(request.headers['Accept-Encoding'], 'identity');
        expect(request.followRedirects, isFalse);
      }
      final cacheFiles = await cache
          .list()
          .where((file) => file.path.endsWith('.json'))
          .toList();
      expect(cacheFiles, hasLength(1));
      final json = await File(cacheFiles.single.path).readAsString();
      expect(json, isNot(contains('PRIVATE')));
      expect(json, isNot(contains('cdn.example')));
      expect(json, isNot(contains('Bound-115-UA')));
      expect(
        await cache
            .list()
            .where((file) => file.path.contains('metadata-probe-'))
            .toList(),
        isEmpty,
      );
    },
  );

  test('persistent cache survives reader recreation and invalidates by version/account', () async {
    final client = _RangeClient({0: _flac()});
    final reader = CloudAudioMetadataReader(
      cacheDirectory: cache,
      httpClient: client,
    );
    final first = await reader.enrich(
      _track(),
      cacheScope: 'one',
      resolveSource: (_) async => _source(),
    );
    reader.dispose();
    final calls = client.requests.length;
    final reopened = CloudAudioMetadataReader(
      cacheDirectory: cache,
      httpClient: client,
    );
    addTearDown(reopened.dispose);
    final cached = await reopened.enrich(
      _track(),
      cacheScope: 'one',
      resolveSource: (_) async =>
          throw StateError('cache should avoid URL resolution'),
    );
    expect(cached.title, first.title);
    expect(cached.coverPath, first.coverPath);
    expect(client.requests.length, calls);
    await reopened.enrich(
      _track(modifiedAt: 101),
      cacheScope: 'one',
      resolveSource: (_) async => _source(),
    );
    expect(client.requests.length, greaterThan(calls));
    final afterModified = client.requests.length;
    await reopened.enrich(
      _track(),
      cacheScope: 'two',
      resolveSource: (_) async => _source(),
    );
    expect(client.requests.length, greaterThan(afterModified));
  });

  test(
    'HTTP 200 is a best-effort miss with a persistent ten-minute retry TTL',
    () async {
      final client = _RangeClient({0: _flac()})..ignoreRange = true;
      var now = DateTime(2026, 12, 3);
      final reader = CloudAudioMetadataReader(
        cacheDirectory: cache,
        httpClient: client,
        now: () => now,
      );
      addTearDown(reader.dispose);
      Future<MusicTrack> enrich() => reader.enrich(
        _track(),
        cacheScope: 'one',
        resolveSource: (_) async => _source(),
      );
      expect((await enrich()).metadataLoaded, isFalse);
      final calls = client.requests.length;
      expect((await enrich()).metadataLoaded, isFalse);
      expect(client.requests.length, calls);
      now = now.add(const Duration(minutes: 11));
      client.ignoreRange = false;
      expect((await enrich()).metadataLoaded, isTrue);
      expect(client.requests.length, greaterThan(calls));
    },
  );

  test(
    'cancellation stops enrichment and never negative-caches that attempt',
    () async {
      final client = _RangeClient({0: _flac()});
      var cancelled = false;
      client.onResponse = () => cancelled = true;
      final reader = CloudAudioMetadataReader(
        cacheDirectory: cache,
        httpClient: client,
      );
      addTearDown(reader.dispose);
      final result = await reader.enrich(
        _track(),
        cacheScope: 'one',
        resolveSource: (_) async => _source(),
        isCancelled: () => cancelled,
      );
      expect(result.metadataLoaded, isFalse);
      expect(await cache.list().toList(), isEmpty);
      cancelled = false;
      client.onResponse = null;
      final retry = await reader.enrich(
        _track(),
        cacheScope: 'one',
        resolveSource: (_) async => _source(),
      );
      expect(retry.metadataLoaded, isTrue);
    },
  );

  test(
    'expired CDN source refreshes once and retains its binding headers',
    () async {
      final client = _RangeClient({0: _flac()})..expireOnce = true;
      final reader = CloudAudioMetadataReader(
        cacheDirectory: cache,
        httpClient: client,
      );
      addTearDown(reader.dispose);
      final refreshes = <bool>[];
      final track = await reader.enrich(
        _track(),
        cacheScope: 'one',
        resolveSource: (refresh) async {
          refreshes.add(refresh);
          return _source(refresh ? 'refreshed' : 'expired');
        },
      );
      expect(track.metadataLoaded, isTrue);
      expect(refreshes, [false, true]);
    },
  );

  test(
    'invalid Content-Range and oversized ID3 tags keep filename fallback',
    () async {
      final invalid = _RangeClient({0: _flac()})..invalidContentRange = true;
      final reader = CloudAudioMetadataReader(
        cacheDirectory: cache,
        httpClient: invalid,
      );
      addTearDown(reader.dispose);
      final result = await reader.enrich(
        _track(),
        cacheScope: 'invalid',
        resolveSource: (_) async => _source(),
      );
      expect(result.title, 'Filename fallback');
      expect(result.metadataLoaded, isFalse);

      final huge = _RangeClient({
        0: Uint8List.fromList([73, 68, 51, 3, 0, 0, 0x7f, 0x7f, 0x7f, 0x7f]),
      });
      final another = CloudAudioMetadataReader(
        cacheDirectory: cache,
        httpClient: huge,
      );
      addTearDown(another.dispose);
      expect(
        (await another.enrich(
          _track(extension: 'mp3'),
          cacheScope: 'huge',
          resolveSource: (_) async => _source(),
        )).metadataLoaded,
        isFalse,
      );
      expect(huge.receivedBytes, lessThanOrEqualTo(64 * 1024));
    },
  );

  test(
    'MP3 ID3v2 text, cover, and lyrics preserve full-file API duration',
    () async {
      final client = _RangeClient({0: _id3()});
      final reader = CloudAudioMetadataReader(
        cacheDirectory: cache,
        httpClient: client,
      );
      addTearDown(reader.dispose);
      final result = await reader.enrich(
        _track(extension: 'mp3'),
        cacheScope: 'mp3',
        resolveSource: (_) async => _source(),
      );
      expect(result.metadataLoaded, isTrue);
      expect(result.title, 'ID3 title');
      expect(result.artist, 'ID3 artist');
      expect(result.lyrics, '[00:02.00]ID3 lyric');
      expect(result.duration, const Duration(minutes: 4));
      expect(result.coverPath, isNotEmpty);
      expect(client.receivedBytes, lessThan(128 * 1024));
    },
  );

  test('M4A reads moov at the end while skipping a large mdat', () async {
    final ftyp = _box('ftyp', [
      ...ascii.encode('M4A '),
      0,
      0,
      0,
      0,
      ...ascii.encode('M4A '),
    ]);
    final moov = _box(
      'moov',
      _box(
        'udta',
        _box('meta', [
          0,
          0,
          0,
          0,
          ..._box('ilst', [
            ..._box(
              '©nam',
              _box('data', [
                0,
                0,
                0,
                1,
                0,
                0,
                0,
                0,
                ...utf8.encode('M4A title'),
              ]),
            ),
            ..._box(
              '©lyr',
              _box('data', [
                0,
                0,
                0,
                1,
                0,
                0,
                0,
                0,
                ...utf8.encode('M4A lyric'),
              ]),
            ),
          ]),
        ]),
      ),
    );
    final mdatSize = _largeSize - ftyp.length - moov.length;
    final mdatHeader = Uint8List(8);
    ByteData.sublistView(mdatHeader).setUint32(0, mdatSize);
    mdatHeader.setRange(4, 8, ascii.encode('mdat'));
    final client = _RangeClient({
      0: ftyp,
      ftyp.length: mdatHeader,
      _largeSize - moov.length: moov,
    });
    final reader = CloudAudioMetadataReader(
      cacheDirectory: cache,
      httpClient: client,
    );
    addTearDown(reader.dispose);
    final result = await reader.enrich(
      _track(extension: 'm4a'),
      cacheScope: 'm4a',
      resolveSource: (_) async => _source(),
    );
    expect(result.metadataLoaded, isTrue);
    expect(result.title, 'M4A title');
    expect(result.lyrics, 'M4A lyric');
    expect(client.receivedBytes, lessThan(128 * 1024));
  });

  test(
    'unsupported formats do not resolve a URL or pretend metadata loaded',
    () async {
      final reader = CloudAudioMetadataReader(cacheDirectory: cache);
      addTearDown(reader.dispose);
      var resolved = false;
      final result = await reader.enrich(
        _track(extension: 'ogg'),
        cacheScope: 'one',
        resolveSource: (_) async {
          resolved = true;
          return _source();
        },
      );
      expect(resolved, isFalse);
      expect(result.metadataLoaded, isFalse);
    },
  );

  test('transport exceptions redact signed URLs and header values', () async {
    final client = MockClient(
      (request) async => throw http.ClientException(
        'PRIVATE token at ${request.url}',
        request.url,
      ),
    );
    final reader = BoundedRangeReader(client: client, source: _source());
    await expectLater(
      reader.read(0, 32),
      throwsA(
        isA<CloudMetadataReadException>().having(
          (error) => error.toString(),
          'safe error',
          isNot(contains('PRIVATE')),
        ),
      ),
    );
    client.close();
  });

  test('cancellation promptly releases a stalled response stream', () async {
    var cancelled = false;
    final listening = Completer<void>();
    final released = Completer<void>();
    final body = StreamController<List<int>>(
      onListen: () => listening.complete(),
      onCancel: () => released.complete(),
    );
    final client = _CallbackClient(
      (_) async => http.StreamedResponse(
        body.stream,
        206,
        contentLength: 32,
        headers: const {'content-range': 'bytes 0-31/128'},
      ),
    );
    final reader = BoundedRangeReader(
      client: client,
      source: _source(),
      isCancelled: () => cancelled,
    );
    final result = expectLater(
      reader.read(0, 32),
      throwsA(
        isA<CloudMetadataReadException>().having(
          (error) => error.cancelled,
          'cancelled',
          isTrue,
        ),
      ),
    );
    await listening.future;
    cancelled = true;
    await result.timeout(const Duration(seconds: 2));
    await released.future.timeout(const Duration(seconds: 1));
    await body.close();
    client.close();
  });

  test('cancellation releases an unclaimed late HTTP response', () async {
    var cancelled = false;
    final sent = Completer<void>();
    final lateResponse = Completer<http.StreamedResponse>();
    final released = Completer<void>();
    final body = StreamController<List<int>>(
      onCancel: () => released.complete(),
    );
    final client = _CallbackClient((_) {
      sent.complete();
      return lateResponse.future;
    });
    final reader = BoundedRangeReader(
      client: client,
      source: _source(),
      isCancelled: () => cancelled,
    );
    final result = expectLater(
      reader.read(0, 32),
      throwsA(
        isA<CloudMetadataReadException>().having(
          (error) => error.cancelled,
          'cancelled',
          isTrue,
        ),
      ),
    );
    await sent.future;
    cancelled = true;
    await result.timeout(const Duration(seconds: 2));
    lateResponse.complete(http.StreamedResponse(body.stream, 200));
    await released.future.timeout(const Duration(seconds: 1));
    await body.close();
    client.close();
  });

  test('a response exceeding its declared range is rejected safely', () async {
    final client = _CallbackClient(
      (_) async => http.StreamedResponse(
        Stream.value(List<int>.filled(33, 1)),
        206,
        contentLength: 32,
        headers: const {'content-range': 'bytes 0-31/128'},
      ),
    );
    final reader = BoundedRangeReader(client: client, source: _source());
    await expectLater(
      reader.read(0, 32),
      throwsA(
        isA<CloudMetadataReadException>().having(
          (error) => error.toString(),
          'safe error',
          isNot(contains('PRIVATE')),
        ),
      ),
    );
    client.close();
  });

  test('gateway keeps directory enumeration independent and exposes real enrichment', () async {
    final rangeClient = _RangeClient({0: _flac()});
    final metadataReader = CloudAudioMetadataReader(
      cacheDirectory: cache,
      httpClient: rangeClient,
    );
    final api = Open115Client(
      minRequestInterval: Duration.zero,
      httpClient: MockClient((request) async {
        if (request.url.path == '/open/user/info') {
          return http.Response(
            jsonEncode({
              'state': true,
              'data': {'user_id': 7, 'user_name': 'Test'},
            }),
            200,
          );
        }
        if (request.url.path == '/open/ufile/files') {
          return http.Response(
            jsonEncode({
              'state': true,
              'count': 1,
              'data': [
                {
                  'fid': 'cloud-file',
                  'pid': '0',
                  'fc': '1',
                  'fn': 'fallback.flac',
                  'fs': _largeSize,
                  'ico': 'flac',
                  'pc': 'pick-code',
                },
              ],
            }),
            200,
          );
        }
        if (request.url.path == '/open/ufile/downurl') {
          return http.Response(
            jsonEncode({
              'state': true,
              'data': {
                'cloud-file': {
                  'url': {'url': _source().uri.toString()},
                  'file_size': _largeSize,
                  'file_name': 'fallback.flac',
                },
              },
            }),
            200,
          );
        }
        return http.Response('not found', 404);
      }),
    );
    final auth = AuthSession(
      client: api,
      tokenStore: InMemoryTokenStore(
        const AuthTokens(
          accessToken: 'test-access',
          refreshToken: 'test-refresh',
        ),
      ),
    );
    await auth.restore();
    final gateway = Open115Gateway(
      authSession: auth,
      client: api,
      metadataReader: metadataReader,
    );
    addTearDown(() {
      gateway.dispose();
      auth.dispose();
      api.dispose();
    });
    final listed = await gateway.listTracks('0');
    expect(listed, hasLength(1));
    expect(rangeClient.requests, isEmpty);
    final enriched = await gateway.enrichTracks(listed);
    expect(enriched.single.metadataLoaded, isTrue);
    expect(enriched.single.title, 'Cloud title');
    expect(rangeClient.requests.first.headers['User-Agent'], api.userAgent);
  });
}

Uint8List _flac() {
  final streamInfo = Uint8List(34);
  ByteData.sublistView(streamInfo)
      .setUint64(10, (44100 << 44) | (1 << 41) | (15 << 36) | 441000);
  final comments = [
    'TITLE=Cloud title',
    'ARTIST=Cloud artist',
    'ALBUM=Cloud album',
    'ALBUMARTIST=Album artist',
    'LYRICS=[00:01.00]Cloud lyric',
  ].map(utf8.encode).toList();
  final vorbis = BytesBuilder();
  void little(int value) => vorbis.add(
    (ByteData(4)..setUint32(0, value, Endian.little)).buffer.asUint8List(),
  );
  little(0);
  little(comments.length);
  for (final comment in comments) {
    little(comment.length);
    vorbis.add(comment);
  }
  final picture = BytesBuilder();
  void big(int value) =>
      picture.add((ByteData(4)..setUint32(0, value)).buffer.asUint8List());
  big(3);
  big(9);
  picture.add(ascii.encode('image/png'));
  big(0);
  for (var i = 0; i < 4; i++) {
    big(1);
  }
  big(_png.length);
  picture.add(_png);
  List<int> block(int type, List<int> bytes) => [
    type,
    (bytes.length >> 16) & 0xff,
    (bytes.length >> 8) & 0xff,
    bytes.length & 0xff,
    ...bytes,
  ];
  return Uint8List.fromList([
    ...ascii.encode('fLaC'),
    ...block(0, streamInfo),
    ...block(4, vorbis.takeBytes()),
    ...block(0x86, picture.takeBytes()),
  ]);
}

Uint8List _id3() {
  List<int> frame(String id, List<int> bytes) => [
    ...ascii.encode(id),
    ...(ByteData(4)..setUint32(0, bytes.length)).buffer.asUint8List(),
    0,
    0,
    ...bytes,
  ];
  final payload = Uint8List.fromList([
    ...frame('TIT2', [3, ...utf8.encode('ID3 title')]),
    ...frame('TPE1', [3, ...utf8.encode('ID3 artist')]),
    ...frame('USLT', [
      3,
      ...ascii.encode('eng'),
      0,
      ...utf8.encode('[00:02.00]ID3 lyric'),
    ]),
    ...frame('APIC', [3, ...ascii.encode('image/png'), 0, 3, 0, ..._png]),
  ]);
  final size = payload.length;
  return Uint8List.fromList([
    ...ascii.encode('ID3'),
    3,
    0,
    0,
    (size >> 21) & 0x7f,
    (size >> 14) & 0x7f,
    (size >> 7) & 0x7f,
    size & 0x7f,
    ...payload,
  ]);
}

Uint8List _box(String type, List<int> payload) => Uint8List.fromList([
  ...(ByteData(4)..setUint32(0, payload.length + 8)).buffer.asUint8List(),
  ...latin1.encode(type),
  ...payload,
]);
