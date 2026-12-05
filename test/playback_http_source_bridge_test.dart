import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/features/playback/data/playback_http_source_bridge.dart';
import 'package:tuneberth/features/playback/domain/playback_source.dart';

final class _Origin {
  _Origin(this.server);
  final HttpServer server;
  final requests = <({String path, Map<String, List<String>> headers})>[];
  Future<void> Function(HttpRequest)? handler;
  late final StreamSubscription<HttpRequest> subscription;

  static Future<_Origin> start() async {
    final result = _Origin(
      await HttpServer.bind(InternetAddress.loopbackIPv4, 0),
    );
    result.subscription = result.server.listen((request) {
      final headers = <String, List<String>>{};
      request.headers.forEach((key, values) => headers[key] = List.of(values));
      result.requests.add((path: request.uri.path, headers: headers));
      unawaited(
        Future<void>.sync(() => result.handler!(request)).catchError((
          Object _,
        ) {
          unawaited(
            request.response.close().catchError((Object _) => request.response),
          );
        }),
      );
    });
    return result;
  }

  Uri uri(String path) => Uri.http('127.0.0.1:${server.port}', path);
  Future<void> close() async {
    await server.close(force: true);
    await subscription.cancel();
  }
}

typedef _Reply = ({
  int status,
  List<int> bytes,
  Map<String, List<String>> headers,
});

Future<_Reply> _request(
  Uri uri, {
  String method = 'GET',
  Map<String, String> headers = const {},
}) async {
  final client = HttpClient()..autoUncompress = false;
  try {
    final request = await client.openUrl(method, uri);
    headers.forEach(request.headers.set);
    final response = await request.close();
    final copied = <String, List<String>>{};
    response.headers.forEach((name, values) => copied[name] = List.of(values));
    final bytes = await response.fold(
      <int>[],
      (bytes, next) => bytes..addAll(next),
    );
    return (status: response.statusCode, bytes: bytes, headers: copied);
  } finally {
    client.close(force: true);
  }
}

void _audio(HttpRequest request, List<int> bytes) {
  request.response.headers.contentType = ContentType('audio', 'wav');
  request.response.contentLength = bytes.length;
  if (request.method != 'HEAD') request.response.add(bytes);
}

void main() {
  late _Origin origin;
  late PlaybackHttpSourceBridge bridge;
  final data = List<int>.generate(8192, (index) => index % 251);
  PlaybackSource source({
    String trackId = '115:a',
    String path = '/audio',
    Map<String, String> headers = const {},
    DateTime? expiresAt,
  }) => PlaybackSource(
    trackId: trackId,
    uri: origin.uri(path),
    headers: headers,
    expiresAt: expiresAt,
  );

  setUp(() async {
    origin = await _Origin.start();
    origin.handler = (request) async {
      _audio(request, data);
      await request.response.close();
    };
    bridge = PlaybackHttpSourceBridge();
  });
  tearDown(() async {
    await bridge.close();
    await origin.close();
  });

  test('two occurrences of one URI keep credentials independent and do no eager IO', () async {
    final a = await bridge.open(
      source(headers: {'User-Agent': 'agent-a', 'Authorization': 'bound-a'}),
    );
    final b = await bridge.open(
      source(headers: {'User-Agent': 'agent-b', 'Authorization': 'bound-b'}),
    );
    expect(origin.requests, isEmpty);
    expect(a.uri.host, '127.0.0.1');
    expect(a.uri, isNot(b.uri));
    expect(a.uri.toString(), isNot(contains('bound-a')));
    expect(a.uri.pathSegments.last.length, 43);
    final replies = await Future.wait([
      _request(
        a.uri,
        headers: {'Authorization': 'local-overwrite', 'Cookie': 'local-cookie'},
      ),
      _request(b.uri),
    ]);
    expect(replies.every((reply) => reply.status == 200), isTrue);
    for (final reply in replies) {
      expect(reply.bytes, data);
    }
    expect(
      origin.requests
          .map((request) => request.headers['authorization']?.single)
          .toSet(),
      {'bound-a', 'bound-b'},
    );
    expect(
      origin.requests
          .map((request) => request.headers['user-agent']?.single)
          .toSet(),
      {'agent-a', 'agent-b'},
    );
    expect(
      origin.requests.every((request) => request.headers['cookie'] == null),
      isTrue,
    );
    expect(
      origin.requests.every(
        (request) => request.headers['accept-encoding']?.single == 'identity',
      ),
      isTrue,
    );
    await a.close();
    expect((await _request(a.uri)).status, 410);
    expect((await _request(b.uri)).status, 200);
  });

  test(
    'open fixed and suffix ranges preserve exact bytes and validators',
    () async {
      origin.handler = (request) async {
        final range = request.headers.value(HttpHeaders.rangeHeader)!;
        final (first, last) = switch (range) {
          'bytes=100-' => (100, data.length - 1),
          'bytes=20-39' => (20, 39),
          'bytes=-7' => (data.length - 7, data.length - 1),
          _ => throw StateError('unexpected fixture range'),
        };
        expect(request.headers.value(HttpHeaders.ifRangeHeader), '"version-a"');
        request.response.statusCode = 206;
        request.response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes $first-$last/${data.length}',
        );
        _audio(request, data.sublist(first, last + 1));
        await request.response.close();
      };
      final lease = await bridge.open(source());
      for (final (range, expected) in [
        ('bytes=100-', data.sublist(100)),
        ('bytes=20-39', data.sublist(20, 40)),
        ('bytes=-7', data.sublist(data.length - 7)),
      ]) {
        final reply = await _request(
          lease.uri,
          headers: {'Range': range, 'If-Range': '"version-a"'},
        );
        expect(reply.status, 206);
        expect(reply.bytes, expected);
      }
    },
  );

  test('HEAD retains content length without downloading a body and filters response headers', () async {
    origin.handler = (request) async {
      request.response.headers.set(HttpHeaders.etagHeader, '"fixture"');
      request.response.headers.set(
        HttpHeaders.setCookieHeader,
        'private-cookie',
      );
      request.response.headers.set('X-Origin-Secret', 'private-value');
      _audio(request, data);
      await request.response.close();
    };
    final lease = await bridge.open(source());
    final reply = await _request(lease.uri, method: 'HEAD');
    expect(reply.status, 200);
    expect(reply.bytes, isEmpty);
    expect(reply.headers['content-length'], ['${data.length}']);
    expect(reply.headers['etag'], ['"fixture"']);
    expect(reply.headers['set-cookie'], isNull);
    expect(reply.headers['x-origin-secret'], isNull);
    expect(reply.headers['cache-control'], ['no-store']);
  });

  test('invalid methods tokens and ranges never contact upstream', () async {
    final lease = await bridge.open(source());
    expect((await _request(lease.uri, method: 'POST')).status, 405);
    expect(
      (await _request(lease.uri.replace(path: '/audio/unknown'))).status,
      410,
    );
    expect(
      (await _request(lease.uri.replace(query: 'upstream=secret'))).status,
      400,
    );
    for (final range in [
      'bytes=-0',
      'bytes=2-1',
      'bytes=-',
      'bytes=0-1,2-3',
      'units=0-1',
      'bytes=999999999999999999999999-',
    ]) {
      expect(
        (await _request(lease.uri, headers: {'Range': range})).status,
        400,
      );
    }
    expect(
      (await _request(lease.uri, headers: {'If-Range': '"validator"'})).status,
      400,
    );
    expect(origin.requests, isEmpty);
  });

  test('expiry refresh happens before any upstream request and remains occurrence-local', () async {
    final now = DateTime.utc(2026, 12, 4);
    await bridge.close();
    bridge = PlaybackHttpSourceBridge(clock: () => now);
    var refreshes = 0;
    final lease = await bridge.open(
      source(path: '/old', expiresAt: now.add(const Duration(seconds: 10))),
      resolveSource: (force) async {
        expect(force, isTrue);
        refreshes++;
        return source(
          path: '/new',
          headers: {'User-Agent': 'renewed'},
          expiresAt: now.add(const Duration(minutes: 5)),
        );
      },
    );
    expect((await _request(lease.uri)).status, 200);
    expect(refreshes, 1);
    expect(origin.requests.single.path, '/new');
    expect(origin.requests.single.headers['user-agent'], ['renewed']);
    expect(lease.uri.pathSegments.last.length, 43);
  });

  test('concurrent 403 responses share one refresh and retry with new bound headers', () async {
    final entered = Completer<void>();
    final release = Completer<void>();
    addTearDown(() {
      if (!release.isCompleted) release.complete();
    });
    origin.handler = (request) async {
      if (request.uri.path == '/old') {
        request.response.statusCode = 403;
        request.response.write('private-upstream-secret');
      } else {
        expect(request.headers.value('Authorization'), 'new-secret');
        _audio(request, data);
      }
      await request.response.close();
    };
    var refreshes = 0;
    final lease = await bridge.open(
      source(path: '/old'),
      resolveSource: (_) async {
        refreshes++;
        if (!entered.isCompleted) entered.complete();
        await release.future;
        return source(path: '/new', headers: {'Authorization': 'new-secret'});
      },
    );
    final replies = Future.wait([_request(lease.uri), _request(lease.uri)]);
    await entered.future;
    await Future<void>.delayed(const Duration(milliseconds: 10));
    release.complete();
    expect((await replies).every((reply) => reply.status == 200), isTrue);
    expect(refreshes, 1);
    expect(
      origin.requests.where((request) => request.path == '/old'),
      hasLength(2),
    );
    expect(
      origin.requests.where((request) => request.path == '/new'),
      hasLength(2),
    );
  });

  test(
    'second forbidden response stops retry and never echoes upstream details',
    () async {
      origin.handler = (request) async {
        request.response.statusCode = 403;
        request.response.write('credential-bearing-uri private-auth');
        await request.response.close();
      };
      var refreshes = 0;
      final lease = await bridge.open(
        source(),
        resolveSource: (_) async {
          refreshes++;
          return source(path: '/renewed');
        },
      );
      final reply = await _request(lease.uri);
      expect(reply.status, 403);
      expect(refreshes, 1);
      expect(origin.requests, hasLength(2));
      expect(utf8.decode(reply.bytes), 'Audio source unavailable');
    },
  );

  test(
    'an epoch change during refresh cannot initiate an upstream request',
    () async {
      final entered = Completer<void>();
      final release = Completer<void>();
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      var current = true;
      final lease = await bridge.open(
        source(expiresAt: DateTime.utc(2000)),
        isCurrent: () => current,
        resolveSource: (_) async {
          entered.complete();
          await release.future;
          return source(path: '/private-new-account');
        },
      );
      final reply = _request(lease.uri);
      await entered.future;
      current = false;
      release.complete();
      expect((await reply).status, 410);
      expect(origin.requests, isEmpty);
    },
  );

  test('a refreshed source cannot change track identity', () async {
    final lease = await bridge.open(
      source(expiresAt: DateTime.utc(2000)),
      resolveSource: (_) async => source(trackId: '115:other'),
    );
    final reply = await _request(lease.uri);
    expect(reply.status, 502);
    expect(origin.requests, isEmpty);
  });

  test(
    'redirect keeps same-origin headers and strips cross-origin credentials',
    () async {
      final destination = await _Origin.start();
      addTearDown(destination.close);
      destination.handler = (request) async {
        _audio(request, data);
        await request.response.close();
      };
      origin.handler = (request) async {
        request.response.statusCode = 302;
        request.response.headers.set(
          'Location',
          request.uri.path == '/first'
              ? '/second'
              : destination.uri('/final').toString(),
        );
        await request.response.close();
      };
      final lease = await bridge.open(
        source(
          path: '/first',
          headers: {
            'User-Agent': 'cdn-bound-agent',
            'Authorization': 'private-auth',
            'Cookie': 'private-cookie',
            'X-Api-Key': 'private-key',
          },
        ),
      );
      expect((await _request(lease.uri)).bytes, data);
      expect(origin.requests, hasLength(2));
      expect(
        origin.requests.every(
          (request) =>
              request.headers['authorization']?.single == 'private-auth',
        ),
        isTrue,
      );
      expect(destination.requests.single.headers['user-agent'], [
        'cdn-bound-agent',
      ]);
      expect(destination.requests.single.headers['authorization'], isNull);
      expect(destination.requests.single.headers['cookie'], isNull);
      expect(destination.requests.single.headers['x-api-key'], isNull);
    },
  );

  test('redirect loop and unsupported protocol are bounded failures', () async {
    origin.handler = (request) async {
      request.response.statusCode = 302;
      request.response.headers.set('Location', '/loop');
      await request.response.close();
    };
    final lease = await bridge.open(source(path: '/loop'));
    expect((await _request(lease.uri)).status, 502);
    expect(origin.requests, hasLength(1));
    origin.handler = (request) async {
      request.response.statusCode = 302;
      request.response.headers.set('Location', 'file:///private/file.wav');
      await request.response.close();
    };
    expect((await _request(lease.uri)).status, 502);
    expect(origin.requests, hasLength(2));
  });

  test(
    'wrong partial range and text responses never enter the audio body',
    () async {
      final lease = await bridge.open(source());
      origin.handler = (request) async {
        request.response.statusCode = 206;
        request.response.headers.set('Content-Range', 'bytes 4-6/8192');
        _audio(request, [1, 2, 3]);
        await request.response.close();
      };
      expect(
        (await _request(lease.uri, headers: {'Range': 'bytes=3-5'})).status,
        502,
      );
      origin.handler = (request) async {
        request.response.headers.contentType = ContentType.html;
        request.response.write('<html>private-login</html>');
        await request.response.close();
      };
      final reply = await _request(lease.uri);
      expect(reply.status, 502);
      expect(utf8.decode(reply.bytes), 'Audio source unavailable');
    },
  );

  test(
    'a stalled upstream times out without stranding later requests',
    () async {
      await bridge.close();
      bridge = PlaybackHttpSourceBridge(
        requestTimeout: const Duration(milliseconds: 80),
      );
      origin.handler = (request) async {};
      final lease = await bridge.open(source());
      final reply = await _request(lease.uri)
          .timeout(const Duration(seconds: 2));
      expect(reply.status, 502);
      origin.handler = (request) async {
        _audio(request, data);
        await request.response.close();
      };
      expect((await _request(lease.uri)).bytes, data);
    },
  );

  test('per-lease concurrency bound rejects extra work without another upstream request', () async {
    await bridge.close();
    bridge = PlaybackHttpSourceBridge(maxRequestsPerLease: 1);
    final entered = Completer<void>();
    final release = Completer<void>();
    addTearDown(() {
      if (!release.isCompleted) release.complete();
    });
    origin.handler = (request) async {
      entered.complete();
      await release.future;
      _audio(request, data);
      await request.response.close();
    };
    final lease = await bridge.open(source());
    final first = _request(lease.uri);
    await entered.future;
    expect((await _request(lease.uri)).status, 503);
    expect(origin.requests, hasLength(1));
    release.complete();
    expect((await first).bytes, data);
  });

  test(
    'lease close aborts an idle stream and bridge close releases its port',
    () async {
      final entered = Completer<void>();
      origin.handler = (request) async {
        request.response.bufferOutput = false;
        request.response.headers.contentType = ContentType('audio', 'wav');
        request.response.contentLength = data.length;
        request.response.add(data.sublist(0, 100));
        await request.response.flush();
        entered.complete();
      };
      final lease = await bridge.open(source());
      final client = HttpClient();
      addTearDown(() => client.close(force: true));
      final request = await client
          .getUrl(lease.uri)
          .timeout(const Duration(seconds: 2));
      final response = await request.close().timeout(
        const Duration(seconds: 2),
      );
      final firstBytes = Completer<void>();
      final received = <int>[];
      final reading = expectLater(
        response.map((bytes) {
          received.addAll(bytes);
          if (received.length >= 100 && !firstBytes.isCompleted) {
            firstBytes.complete();
          }
          return bytes;
        }).drain<void>(),
        throwsA(isA<HttpException>()),
      );
      await entered.future;
      await firstBytes.future.timeout(const Duration(seconds: 2));
      expect(received, data.sublist(0, 100));
      await lease.close().timeout(const Duration(seconds: 2));
      await reading.timeout(const Duration(seconds: 2));
      expect((await _request(lease.uri)).status, 410);
      await expectLater(
        ServerSocket.bind(
          InternetAddress.loopbackIPv4,
          lease.uri.port,
          shared: false,
        ).timeout(const Duration(seconds: 2)),
        throwsA(isA<SocketException>()),
      );
      await bridge.close().timeout(const Duration(seconds: 2));
      // Exclusively rebinding the exact endpoint proves the listener was
      // released, rather than only observing a refused connection. Keep the
      // live-listener assertion above so this probe cannot pass vacuously.
      final replacement = await ServerSocket.bind(
        InternetAddress.loopbackIPv4,
        lease.uri.port,
        shared: false,
      ).timeout(const Duration(seconds: 2));
      try {
        expect(replacement.port, lease.uri.port);
      } finally {
        await replacement.close();
      }
    },
  );

  test('lease close truncates an unknown-length idle body', () async {
    origin.handler = (request) async {
      request.response.bufferOutput = false;
      request.response.headers.contentType = ContentType('audio', 'wav');
      request.response.add(data.sublist(0, 100));
      await request.response.flush();
    };
    final lease = await bridge.open(source());
    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    final response = await (await client.getUrl(lease.uri))
        .close()
        .timeout(const Duration(seconds: 2));
    expect(response.contentLength, -1);
    final firstBytes = Completer<void>();
    final received = <int>[];
    final reading = expectLater(
      response.map((bytes) {
        received.addAll(bytes);
        if (received.length >= 100 && !firstBytes.isCompleted) {
          firstBytes.complete();
        }
        return bytes;
      }).drain<void>(),
      throwsA(isA<HttpException>()),
    );
    await firstBytes.future.timeout(const Duration(seconds: 2));
    expect(received, data.sublist(0, 100));
    await lease.close().timeout(const Duration(seconds: 2));
    await reading.timeout(const Duration(seconds: 2));
    expect((await _request(lease.uri)).status, 410);
    await bridge.close().timeout(const Duration(seconds: 2));
  });

  test('unknown-length GET streams incrementally and HEAD has no fabricated length', () async {
    final continueBody = Completer<void>();
    addTearDown(() {
      if (!continueBody.isCompleted) continueBody.complete();
    });
    origin.handler = (request) async {
      request.response.bufferOutput = false;
      request.response.headers.contentType = ContentType('audio', 'wav');
      if (request.method == 'GET') {
        request.response.add(data.sublist(0, 100));
        await request.response.flush();
        await continueBody.future;
        request.response.add(data.sublist(100));
      }
      await request.response.close();
    };
    final lease = await bridge.open(source());
    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    final response = await (await client.getUrl(lease.uri))
        .close()
        .timeout(const Duration(seconds: 2));
    expect(response.contentLength, -1);
    final firstBytes = Completer<void>();
    final received = <int>[];
    final reading = response.forEach((bytes) {
      received.addAll(bytes);
      if (received.length >= 100 && !firstBytes.isCompleted) {
        firstBytes.complete();
      }
    });
    await firstBytes.future.timeout(const Duration(seconds: 2));
    expect(received, data.sublist(0, 100));
    continueBody.complete();
    await reading.timeout(const Duration(seconds: 2));
    expect(received, data);
    final head = await _request(lease.uri, method: 'HEAD');
    expect(head.status, 200);
    expect(head.bytes, isEmpty);
    expect(head.headers[HttpHeaders.contentLengthHeader], isNull);
  });

  test(
    'source validation and revoked registrations expose only generic errors',
    () async {
      for (final invalid in [
        PlaybackSource(trackId: 'a', uri: Uri.parse('file:///private/path')),
        PlaybackSource(
          trackId: 'a',
          uri: Uri.parse('http://name:password@localhost/private'),
        ),
        source(headers: {'Authorization': 'value\r\nInjected: secret'}),
      ]) {
        await expectLater(
          bridge.open(invalid),
          throwsA(isA<PlaybackHttpBridgeException>()),
        );
      }
      await expectLater(
        bridge.open(source(), isCurrent: () => false),
        throwsA(isA<PlaybackHttpBridgeException>()),
      );
      await bridge.close();
      await expectLater(
        bridge.open(source()),
        throwsA(isA<PlaybackHttpBridgeException>()),
      );
      expect(origin.requests, isEmpty);
    },
  );
}
