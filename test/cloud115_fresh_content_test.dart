import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:tuneberth/core/auth/auth_session.dart';
import 'package:tuneberth/core/auth/auth_tokens.dart';
import 'package:tuneberth/core/auth/token_store.dart';
import 'package:tuneberth/core/network/cloud115_content_identity.dart';
import 'package:tuneberth/core/network/open115_client.dart';
import 'package:tuneberth/core/network/open115_exception.dart';
import 'package:tuneberth/core/network/open115_gateway.dart';
import 'package:tuneberth/core/owner/owner_model_codec.dart';
import 'package:tuneberth/core/owner/owner_rpc.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';

const _sha1 = '0123456789abcdef0123456789abcdef01234567';
const _oldSha1 = '1123456789abcdef0123456789abcdef01234567';

Map<String, Object?> _content({
  String fileId = 'file',
  String sha1 = _sha1,
  Object bytes = 123,
}) => {
  'file_id': fileId,
  'file_category': 1,
  'file_name': 'song.flac',
  'pick_code': 'server-pick',
  'sha1': sha1,
  'size_byte': bytes,
};

http.Response _json(Object? data) => http.Response(
  jsonEncode({'state': true, 'code': 0, 'data': data}),
  200,
  headers: {'content-type': 'application/json; charset=utf-8'},
);

final _cancelled = isA<Open115Exception>().having(
  (error) => error.kind,
  'kind',
  Open115ErrorKind.cancelled,
);

final class _Store implements AuthorizationTokenStore {
  AuthTokens? tokens = const AuthTokens(
    accessToken: 'initial-access',
    refreshToken: 'initial-refresh',
  );
  int generation = 7;

  @override
  int? get authorizationGeneration => generation;
  @override
  Future<AuthTokens?> read() async => tokens;
  @override
  Future<void> write(AuthTokens value) async {
    tokens = value;
  }

  @override
  Future<void> observeForReplacement() async {}
  @override
  Future<void> beginReplacement() async {
    generation++;
    tokens = null;
  }

  @override
  Future<void> clear() async {
    generation++;
    tokens = null;
  }
}

final class _Fixture {
  _Fixture(this.httpClient, this.client, this.session, this.gateway);
  final http.Client httpClient;
  final Open115Client client;
  final AuthSession session;
  final Open115Gateway gateway;

  static Future<_Fixture> create(
    Future<http.Response> Function(http.Request) onRequest, {
    TokenStore? store,
  }) async {
    final httpClient = MockClient((request) async {
      if (request.url.path == '/open/user/info') {
        return _json({'user_id': 'user', 'user_name': 'Fixture'});
      }
      if (request.url.path == '/open/refreshToken') {
        return _json({
          'access_token': 'refreshed-access',
          'refresh_token': 'refreshed-refresh',
          'expires_in': 7200,
        });
      }
      return onRequest(request);
    });
    final client = Open115Client(
      httpClient: httpClient,
      minRequestInterval: Duration.zero,
    );
    final session = AuthSession(
      tokenStore: store ?? _Store(),
      client: client,
      appId: 'fixture-app',
    );
    await session.restore();
    return _Fixture(
      httpClient,
      client,
      session,
      Open115Gateway(authSession: session, client: client),
    );
  }

  void close() {
    gateway.dispose();
    session.dispose();
    client.dispose();
    httpClient.close();
  }
}

void main() {
  test('strict raw content accepts exact official integer/string fields', () {
    for (final bytes in [123, '123']) {
      final raw = _content(sha1: _sha1.toUpperCase(), bytes: bytes);
      final content = Cloud115FileContent.fromFolderInfoJson(
        raw,
        expectedFileId: 'file',
      );
      expect(content.trackId, '115:file');
      expect(content.sha1, _sha1);
      expect(content.byteSize, 123);
    }
    final numericId = _content()..['file_id'] = 42;
    expect(
      Cloud115FileContent.fromFolderInfoJson(
        numericId,
        expectedFileId: '42',
      ).fileId,
      '42',
    );
  });

  final malformed = <String, Object?>{
    'non-object': [],
    'missing file id': _content()..remove('file_id'),
    'wrong file id': _content(fileId: 'another'),
    'non-integer file id': _content()..['file_id'] = 1.5,
    'unsafe integer file id': _content()..['file_id'] = 9007199254740992,
    'directory': _content()..['file_category'] = 0,
    'missing category': _content()..remove('file_category'),
    'fractional category': _content()..['file_category'] = 1.0,
    'boolean category': _content()..['file_category'] = true,
    'short sha1': _content(sha1: 'abc'),
    'non-hex sha1': _content(sha1: 'g123456789abcdef0123456789abcdef01234567'),
    'missing sha1': _content()..remove('sha1'),
    'non-string sha1': _content()..['sha1'] = 123,
    'zero bytes': _content(bytes: 0),
    'negative bytes': _content(bytes: -1),
    'fractional bytes': _content(bytes: 123.4),
    'integer-looking double bytes': _content(bytes: 123.0),
    'decimal string bytes': _content(bytes: '123.0'),
    'scientific string bytes': _content(bytes: '1e3'),
    'whitespace bytes': _content(bytes: ' 123'),
    'signed bytes': _content(bytes: '+123'),
    'boolean bytes': _content(bytes: true),
    'unsafe integer bytes': _content(bytes: 9007199254740992),
    'unsafe string bytes': _content(bytes: '9007199254740992'),
    'missing bytes': _content()..remove('size_byte'),
    // Tolerant list/download aliases must not fill absent content fields.
    'cached aliases': {'fid': 'file', 'fc': 1, 'sha': _sha1, 's': 123},
  };
  for (final entry in malformed.entries) {
    test('strict raw content rejects ${entry.key}', () {
      expect(
        () => Cloud115FileContent.fromFolderInfoJson(
          entry.value,
          expectedFileId: 'file',
        ),
        throwsFormatException,
      );
    });
  }

  test('Owner identity wire roundtrip cannot import a facade boot stamp', () {
    final identity = Cloud115ContentIdentity(
      file: Cloud115FileContent(fileId: 'file', sha1: _sha1, byteSize: 123),
      userId: 'user',
      authorizationGeneration: 7,
      sessionEpoch: 900,
      appId: 'app',
    );
    final encoded = OwnerModelCodec.contentIdentity(identity);
    final decoded = OwnerModelCodec.readContentIdentity(encoded);
    expect(decoded.hasSameAuthorityAs(identity), isTrue);
    expect(decoded.file, identity.file);
    expect(decoded.ownerBootId, isNull);
    expect(
      () => OwnerModelCodec.readContentIdentity({
        ...encoded,
        'ownerBootId': 'boot',
      }),
      throwsA(isA<OwnerProtocolException>()),
    );
    expect(
      () => OwnerModelCodec.contentIdentity(identity.forOwnerBoot('boot')),
      throwsA(isA<OwnerProtocolException>()),
    );
    for (final field in [
      'authorizationGeneration',
      'sessionEpoch',
      'byteSize',
    ]) {
      expect(
        () => OwnerModelCodec.readContentIdentity({...encoded, field: 1.0}),
        throwsA(isA<OwnerProtocolException>()),
      );
    }
  });

  test('fresh HTTP parses one exact raw record and always performs another request', () async {
    var requests = 0;
    final httpClient = MockClient((request) async {
      requests++;
      expect(request.method, 'GET');
      expect(request.url.path, '/open/folder/get_info');
      expect(request.url.queryParameters, {'file_id': 'file'});
      expect(request.headers['Authorization'], 'Bearer current-access');
      return _json(requests == 1 ? _content() : [_content()]);
    });
    final client = Open115Client(
      httpClient: httpClient,
      minRequestInterval: Duration.zero,
    );
    addTearDown(() {
      client.dispose();
      httpClient.close();
    });
    final first = await client.getFreshFileContent(
      accessToken: 'current-access',
      fileId: 'file',
    );
    final second = await client.getFreshFileContent(
      accessToken: 'current-access',
      fileId: 'file',
    );
    expect(first, second);
    expect(requests, 2);
  });

  test(
    'fresh HTTP rejects empty, ambiguous and partial metadata safely',
    () async {
      final responses = <Object?>[
        [],
        [_content(), _content()],
        _content()..remove('sha1'),
        _content(fileId: 'other'),
      ];
      final httpClient = MockClient((_) async => _json(responses.removeAt(0)));
      final client = Open115Client(
        httpClient: httpClient,
        minRequestInterval: Duration.zero,
      );
      addTearDown(() {
        client.dispose();
        httpClient.close();
      });
      while (responses.isNotEmpty) {
        await expectLater(
          client.getFreshFileContent(
            accessToken: 'current-access',
            fileId: 'file',
          ),
          throwsA(
            isA<Open115Exception>().having(
              (error) => error.kind,
              'kind',
              Open115ErrorKind.apiError,
            ),
          ),
        );
      }
    },
  );

  test(
    'gateway bypasses known-track and download caches without replacing them',
    () async {
      var infoCalls = 0;
      var downloadCalls = 0;
      final fixture = await _Fixture.create((request) async {
        if (request.url.path == '/open/folder/get_info') {
          infoCalls++;
          return _json(_content());
        }
        if (request.url.path == '/open/ufile/downurl') {
          downloadCalls++;
          return _json({
            'file': {
              'file_name': 'old.flac',
              'file_size': 999,
              'pick_code': 'old-pick',
              'url': {'url': 'https://fixture.invalid/old'},
            },
          });
        }
        throw StateError('Unexpected route ${request.url.path}');
      });
      addTearDown(fixture.close);
      fixture.gateway.registerKnownTrack(
        const MusicTrack(
          id: '115:file',
          sourceId: 'file',
          sourceType: MusicSourceType.cloud115,
          title: 'Old cache',
          sha1: _oldSha1,
          fileSize: 999,
          pickCode: 'old-pick',
        ),
      );
      final playback = await fixture.gateway.resolvePlayback('115:file');
      final first = await fixture.gateway.fetchFreshContentIdentity('115:file');
      final second = await fixture.gateway.fetchFreshContentIdentity(
        '115:file',
      );
      expect(first.file.sha1, _sha1);
      expect(second.file.sha1, _sha1);
      expect(first.authorizationGeneration, 7);
      expect(first.appId, 'fixture-app');
      expect(infoCalls, 2);
      expect(downloadCalls, 1);
      expect((await fixture.gateway.getTrack('115:file')).sha1, _oldSha1);
      expect(await fixture.gateway.resolvePlayback('115:file'), same(playback));
      expect(infoCalls, 2);
      expect(downloadCalls, 1);
    },
  );

  test(
    'fresh gateway observations never register unknown database tracks',
    () async {
      var infoCalls = 0;
      final fixture = await _Fixture.create((request) async {
        expect(request.url.path, '/open/folder/get_info');
        infoCalls++;
        return _json(_content());
      });
      addTearDown(fixture.close);
      await fixture.gateway.fetchFreshContentIdentity('115:file');
      expect(infoCalls, 1);
      await fixture.gateway.getTrack('115:file');
      expect(infoCalls, 2);
    },
  );

  test(
    'ordinary token refresh preserves durable content authorization',
    () async {
      var rejectNext = false;
      final seenTokens = <String?>[];
      final fixture = await _Fixture.create((request) async {
        seenTokens.add(request.headers['Authorization']);
        if (rejectNext) {
          rejectNext = false;
          return http.Response(
            jsonEncode({
              'state': false,
              'code': 40100001,
              'message': 'expired',
            }),
            200,
          );
        }
        return _json(_content());
      });
      addTearDown(fixture.close);
      final first = await fixture.gateway.fetchFreshContentIdentity('115:file');
      rejectNext = true;
      final second = await fixture.gateway.fetchFreshContentIdentity(
        '115:file',
      );
      expect(first.hasSameAuthorityAs(second), isTrue);
      expect(fixture.gateway.isContentIdentityCurrent(first), isTrue);
      expect(seenTokens, [
        'Bearer initial-access',
        'Bearer initial-access',
        'Bearer refreshed-access',
      ]);
    },
  );

  for (final change in ['app', 'login', 'disconnect', 'dispose']) {
    test(
      'late real metadata is rejected after $change authority changes',
      () async {
        final entered = Completer<void>();
        final response = Completer<http.Response>();
        final fixture = await _Fixture.create((_) {
          entered.complete();
          return response.future;
        });
        addTearDown(fixture.close);
        final checking = expectLater(
          fixture.gateway.fetchFreshContentIdentity('115:file'),
          throwsA(_cancelled),
        );
        await entered.future;
        switch (change) {
          case 'app':
            fixture.session.setAppId('another-app');
          case 'login':
            await fixture.session.signInWithTokens(
              accessToken: 'another-access',
              refreshToken: 'another-refresh',
            );
          case 'disconnect':
            await fixture.session.disconnect();
          case 'dispose':
            fixture.gateway.dispose();
        }
        response.complete(_json(_content()));
        await checking;
      },
    );
  }

  test('lack of durable authorization generation is unavailable without network work', () async {
    var requests = 0;
    final fixture = await _Fixture.create(
      (_) async {
        requests++;
        return _json(_content());
      },
      store: InMemoryTokenStore(
        const AuthTokens(accessToken: 'access', refreshToken: ''),
      ),
    );
    addTearDown(fixture.close);
    await expectLater(
      fixture.gateway.fetchFreshContentIdentity('115:file'),
      throwsA(isA<Open115Exception>()),
    );
    expect(requests, 0);
  });

  test('a reentrant cancellation callback cannot dispose the gateway and start fresh HTTP', () async {
    var requests = 0;
    final fixture = await _Fixture.create((_) async {
      requests++;
      return _json(_content());
    });
    addTearDown(fixture.close);
    await expectLater(
      fixture.gateway.fetchFreshContentIdentity(
        '115:file',
        isCancelled: () {
          fixture.gateway.dispose();
          return false;
        },
      ),
      throwsA(_cancelled),
    );
    expect(requests, 0);
  });

  test(
    'direct fresh gateway never exposes a throwing cancellation callback',
    () async {
      final fixture = await _Fixture.create((_) async => _json(_content()));
      addTearDown(fixture.close);
      await expectLater(
        fixture.gateway.fetchFreshContentIdentity(
          '115:file',
          isCancelled: () => throw StateError('private Bearer secret'),
        ),
        throwsA(
          isA<Open115Exception>().having(
            (error) => error.toString(),
            'safe error',
            isNot(contains('secret')),
          ),
        ),
      );
    },
  );

  test(
    'explicit same-user reauthorization and signout revoke previous identities',
    () async {
      final fixture = await _Fixture.create((_) async => _json(_content()));
      addTearDown(fixture.close);
      final first = await fixture.gateway.fetchFreshContentIdentity('115:file');
      await fixture.session.signInWithTokens(
        accessToken: 'another-access',
        refreshToken: 'another-refresh',
      );
      expect(fixture.gateway.isContentIdentityCurrent(first), isFalse);
      final second = await fixture.gateway.fetchFreshContentIdentity(
        '115:file',
      );
      expect(second.userId, first.userId);
      expect(
        second.authorizationGeneration,
        greaterThan(first.authorizationGeneration),
      );
      await fixture.session.disconnect();
      expect(fixture.gateway.isContentIdentityCurrent(second), isFalse);
    },
  );
}
