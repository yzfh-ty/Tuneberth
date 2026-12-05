import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:tuneberth/app/app_dependencies.dart';
import 'package:tuneberth/core/auth/auth_session.dart';
import 'package:tuneberth/core/auth/auth_tokens.dart';
import 'package:tuneberth/core/auth/token_store.dart';
import 'package:tuneberth/core/network/open115_client.dart';
import 'package:tuneberth/core/network/open115_exception.dart';
import 'package:tuneberth/core/network/open115_gateway.dart';

void main() {
  final cancelled = isA<Open115Exception>().having(
    (error) => error.kind,
    'kind',
    Open115ErrorKind.cancelled,
  );

  test(
    'dependency auth epoch changes revoke playback transports once per session',
    () async {
      var invalidations = 0;
      final client = Open115Client(
        minRequestInterval: Duration.zero,
        httpClient: MockClient(
          (_) async => _json({'user_id': 1, 'user_name': 'test'}),
        ),
      );
      final deps = AppDependencies.createInMemory(
        open115Client: client,
        invalidateCloudPlaybackSources: () async {
          invalidations++;
        },
      );
      addTearDown(deps.dispose);
      await deps.authSession.signInWithTokens(
        accessToken: 'account-a',
        refreshToken: '',
      );
      expect(invalidations, 1);
      await deps.authSession.signInWithTokens(
        accessToken: 'account-b',
        refreshToken: '',
      );
      expect(invalidations, 2);
      await deps.authSession.disconnect();
      expect(invalidations, 3);
    },
  );

  test(
    'transport cleanup failure does not interrupt disconnect or next session',
    () async {
      var invalidations = 0;
      final client = Open115Client(
        minRequestInterval: Duration.zero,
        httpClient: MockClient(
          (_) async => _json({'user_id': 1, 'user_name': 'test'}),
        ),
      );
      final deps = AppDependencies.createInMemory(
        open115Client: client,
        invalidateCloudPlaybackSources: () async {
          invalidations++;
          throw StateError('cleanup failed');
        },
      );
      addTearDown(deps.dispose);
      await deps.authSession.signInWithTokens(
        accessToken: 'account-a',
        refreshToken: '',
      );
      await deps.authSession.disconnect();
      await Future<void>.delayed(Duration.zero);
      expect(invalidations, 2);
      expect(deps.authSession.isConnected, isFalse);
    },
  );

  test('late download URL is rejected after disconnect', () async {
    final started = Completer<void>();
    final response = Completer<http.Response>();
    final fixture = await _Fixture.create((request) {
      expect(request.url.path, '/open/ufile/downurl');
      started.complete();
      return response.future;
    });
    addTearDown(fixture.close);

    final pending = fixture.gateway.resolvePlayback('115:f1', pickCode: 'pc1');
    final rejected = expectLater(pending, throwsA(cancelled));
    await started.future;
    await fixture.session.disconnect();
    response.complete(_download('old'));
    await rejected;

    await expectLater(
      fixture.gateway.resolvePlayback('115:f1', pickCode: 'pc1'),
      throwsA(
        isA<Open115Exception>().having(
          (error) => error.kind,
          'kind',
          Open115ErrorKind.authExpired,
        ),
      ),
    );
  });

  test(
    'late file info cannot start a download under the next account',
    () async {
      final started = Completer<void>();
      final response = Completer<http.Response>();
      var downloads = 0;
      final fixture = await _Fixture.create((request) {
        if (request.url.path == '/open/folder/get_info') {
          started.complete();
          return response.future;
        }
        downloads++;
        return Future.value(_download('unexpected'));
      });
      addTearDown(fixture.close);

      final pending = fixture.gateway.resolvePlayback('115:f1');
      final rejected = expectLater(pending, throwsA(cancelled));
      await started.future;
      await fixture.signInNextAccount();
      response.complete(_info('old-pick-code'));
      await rejected;
      expect(downloads, 0);
    },
  );

  test('late old URL cannot overwrite a new account playback cache', () async {
    final started = Completer<void>();
    final oldResponse = Completer<http.Response>();
    var downloads = 0;
    final fixture = await _Fixture.create((request) {
      expect(request.url.path, '/open/ufile/downurl');
      downloads++;
      if (request.headers['Authorization'] == 'Bearer account-a') {
        started.complete();
        return oldResponse.future;
      }
      return Future.value(_download('new'));
    });
    addTearDown(fixture.close);

    final old = fixture.gateway.resolvePlayback('115:f1', pickCode: 'old-pc');
    final rejected = expectLater(old, throwsA(cancelled));
    await started.future;
    await fixture.signInNextAccount();
    final current = await fixture.gateway.resolvePlayback(
      '115:f1',
      pickCode: 'new-pc',
    );
    oldResponse.complete(_download('old'));
    await rejected;
    final cached = await fixture.gateway.resolvePlayback('115:f1');
    expect(current.uri.path, '/new');
    expect(cached.uri, current.uri);
    expect(downloads, 2);
  });

  test(
    'getTrack rejects stale info without seeding next account metadata',
    () async {
      final started = Completer<void>();
      final oldResponse = Completer<http.Response>();
      var infoCalls = 0;
      final fixture = await _Fixture.create((request) {
        expect(request.url.path, '/open/folder/get_info');
        infoCalls++;
        if (request.headers['Authorization'] == 'Bearer account-a') {
          started.complete();
          return oldResponse.future;
        }
        return Future.value(_info('new-pc', title: 'new.mp3'));
      });
      addTearDown(fixture.close);

      final pending = fixture.gateway.getTrack('115:f1');
      final rejected = expectLater(pending, throwsA(cancelled));
      await started.future;
      await fixture.signInNextAccount();
      final current = await fixture.gateway.getTrack('115:f1');
      oldResponse.complete(_info('old-pc', title: 'old.mp3'));
      await rejected;
      final cached = await fixture.gateway.getTrack('115:f1');
      expect(current.title, 'new');
      expect(cached.title, 'new');
      expect(cached.pickCode, 'new-pc');
      expect(infoCalls, 2);
    },
  );
}

http.Response _json(Map<String, dynamic> data) =>
    http.Response(jsonEncode({'state': true, 'code': 0, 'data': data}), 200);

http.Response _download(String name) => _json({
  'f1': {
    'file_name': '$name.mp3',
    'file_size': 10,
    'pick_code': 'pc',
    'url': {'url': 'https://example.invalid/$name'},
  },
});

http.Response _info(String pickCode, {String title = 'song.mp3'}) => _json({
  'file_id': 'f1',
  'file_category': 1,
  'file_name': title,
  'pick_code': pickCode,
  'size_byte': 10,
});

class _Fixture {
  _Fixture(this.httpClient, this.client, this.session, this.gateway);

  final http.Client httpClient;
  final Open115Client client;
  final AuthSession session;
  final Open115Gateway gateway;

  static Future<_Fixture> create(
    Future<http.Response> Function(http.Request) handle,
  ) async {
    final httpClient = MockClient((request) async {
      if (request.url.path == '/open/user/info') {
        return _json({
          'user_id': request.headers['Authorization'] == 'Bearer account-a'
              ? 1
              : 2,
          'user_name': 'test',
        });
      }
      return handle(request);
    });
    final client = Open115Client(
      httpClient: httpClient,
      minRequestInterval: Duration.zero,
    );
    final session = AuthSession(
      tokenStore: InMemoryTokenStore(
        const AuthTokens(accessToken: 'account-a', refreshToken: ''),
      ),
      client: client,
    );
    await session.restore();
    return _Fixture(
      httpClient,
      client,
      session,
      Open115Gateway(authSession: session, client: client),
    );
  }

  Future<void> signInNextAccount() => session
      .signInWithTokens(accessToken: 'account-b', refreshToken: '')
      .then((_) {});

  void close() {
    gateway.dispose();
    session.dispose();
    client.dispose();
    httpClient.close();
  }
}
