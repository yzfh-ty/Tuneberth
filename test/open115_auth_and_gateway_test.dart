import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:tuneberth/core/auth/auth_session.dart';
import 'package:tuneberth/core/auth/auth_tokens.dart';
import 'package:tuneberth/core/auth/token_store.dart';
import 'package:tuneberth/core/network/open115_client.dart';
import 'package:tuneberth/core/network/open115_config.dart';
import 'package:tuneberth/core/network/open115_gateway.dart';
import 'package:tuneberth/core/network/open115_models.dart';

void main() {
  test('Open115Config defaults to OpenList AppID 100197303', () {
    expect(Open115Config.defaultAppId, '100197303');
  });

  test('PKCE code_challenge matches base64(sha256(code_verifier))', () {
    const verifier = 'tuneberth_test_verifier_1234567890';
    final expected = base64.encode(sha256.convert(utf8.encode(verifier)).bytes);
    expect(Open115Client.computeCodeChallenge(verifier), expected);
  });

  test('QR PKCE flow authenticates and persists tokens cleanly', () async {
    String? sentClientId;
    String? sentChallenge;
    String? sentVerifier;

    final mockHttp = MockClient((request) async {
      final path = request.url.path;
      if (path == '/open/authDeviceCode') {
        sentClientId = request.bodyFields['client_id'];
        sentChallenge = request.bodyFields['code_challenge'];
        return http.Response(
          jsonEncode({
            'state': 1,
            'code': 0,
            'message': '',
            'data': {
              'uid': 'qr-uid-1',
              'time': 1700000000,
              'qrcode': 'https://115.com/scan/qr-uid-1',
              'sign': 'sig-abc',
            },
          }),
          200,
        );
      }
      if (path == '/get/status/') {
        return http.Response(
          jsonEncode({
            'state': 1,
            'code': 0,
            'data': {'status': 2, 'msg': 'ok', 'version': '1.0'},
          }),
          200,
        );
      }
      if (path == '/open/deviceCodeToToken') {
        sentVerifier = request.bodyFields['code_verifier'];
        return http.Response(
          jsonEncode({
            'state': 1,
            'code': 0,
            'data': {
              'access_token': 'acc-token-1',
              'refresh_token': 'ref-token-1',
              'expires_in': 7200,
            },
          }),
          200,
        );
      }
      if (path == '/open/user/info') {
        expect(request.headers['Authorization'], 'Bearer acc-token-1');
        return http.Response.bytes(
          utf8.encode(
            jsonEncode({
              'state': true,
              'code': 0,
              'data': {'user_id': 42, 'user_name': '听泊测试用户'},
            }),
          ),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      }
      return http.Response('not found', 404);
    });

    final store = InMemoryTokenStore();
    final client = Open115Client(
      httpClient: mockHttp,
      minRequestInterval: Duration.zero,
    );
    final session = AuthSession(tokenStore: store, client: client);

    final code = await session.startQrAuth();
    expect(sentClientId, '100197303');
    expect(
      sentChallenge,
      Open115Client.computeCodeChallenge(code.codeVerifier),
    );

    final qrStatus = await session.pollQrStatus(code);
    expect(qrStatus.kind, Open115QrStatusKind.confirmed);

    final user = await session.completeQrAuth(code);
    expect(sentVerifier, code.codeVerifier);
    expect(user.userName, '听泊测试用户');
    expect(session.isConnected, isTrue);

    final persisted = await store.read();
    expect(persisted?.accessToken, 'acc-token-1');
    expect(persisted?.refreshToken, 'ref-token-1');
    expect(persisted.toString(), 'AuthTokens(redacted)');
  });

  test('concurrent token refresh deduplicates requests and preserves rotated token', () async {
    var refreshCalls = 0;
    var apiCalls = 0;

    final mockHttp = MockClient((request) async {
      if (request.url.path == '/open/refreshToken') {
        refreshCalls++;
        await Future<void>.delayed(const Duration(milliseconds: 30));
        return http.Response(
          jsonEncode({
            'state': 1,
            'code': 0,
            'data': {
              'access_token': 'fresh-access',
              // Empty refresh_token simulates partial server response: previous must be preserved.
              'refresh_token': '',
              'expires_in': 7200,
            },
          }),
          200,
        );
      }
      if (request.url.path == '/open/user/info') {
        apiCalls++;
        if (request.headers['Authorization'] == 'Bearer stale-access') {
          return http.Response(
            jsonEncode({
              'state': false,
              'code': 40100001,
              'message': 'access token expired',
            }),
            200,
          );
        }
        return http.Response(
          jsonEncode({
            'state': true,
            'code': 0,
            'data': {'user_id': 7, 'user_name': 'Refreshed'},
          }),
          200,
        );
      }
      return http.Response('not found', 404);
    });

    final store = InMemoryTokenStore(
      const AuthTokens(
        accessToken: 'stale-access',
        refreshToken: 'original-refresh',
      ),
    );
    final client = Open115Client(
      httpClient: mockHttp,
      minRequestInterval: Duration.zero,
    );
    final session = AuthSession(tokenStore: store, client: client);
    await session.restore();
    expect(session.user?.userName, 'Refreshed');
    expect(refreshCalls, 1);

    // Reset to stale token and fire 5 concurrent authenticated requests.
    await store.write(
      const AuthTokens(
        accessToken: 'stale-access',
        refreshToken: 'original-refresh',
      ),
    );
    final session2 = AuthSession(tokenStore: store, client: client);
    // Seed session2 via restore first with valid token? Instead test refreshTokens directly concurrently.
    refreshCalls = 0;
    apiCalls = 0;
    await session2.signInWithTokens(
      accessToken: 'stale-access',
      refreshToken: 'original-refresh',
    );
    expect(refreshCalls, 1);
    expect(apiCalls, 2);

    // Fire 4 concurrent explicit refreshes -> must coalesce into 1 HTTP call.
    refreshCalls = 0;
    final results = await Future.wait([
      session2.refreshTokens(),
      session2.refreshTokens(),
      session2.refreshTokens(),
      session2.refreshTokens(),
    ]);
    expect(refreshCalls, 1);
    expect(results.every((t) => t.accessToken == 'fresh-access'), isTrue);
    expect(results.every((t) => t.refreshToken == 'original-refresh'), isTrue);
  });

  test('Open115Gateway recursively lists audio tracks and resolves playback with UA header', () async {
    final mockHttp = MockClient((request) async {
      if (request.url.path == '/open/user/info') {
        return http.Response(
          jsonEncode({
            'state': true,
            'code': 0,
            'data': {'user_id': 1, 'user_name': 'Tester'},
          }),
          200,
        );
      }
      if (request.url.path == '/open/ufile/files') {
        final cid = request.url.queryParameters['cid'];
        if (cid == '0') {
          return http.Response(
            jsonEncode({
              'state': true,
              'code': 0,
              'count': 3,
              'data': [
                {'fid': 'dir-1', 'pid': '0', 'fc': '0', 'fn': 'Lossless'},
                {
                  'fid': 'doc-1',
                  'pid': '0',
                  'fc': '1',
                  'fn': 'readme.txt',
                  'ico': 'txt',
                },
                {
                  'fid': 'f-1',
                  'pid': '0',
                  'fc': '1',
                  'fn': '01. Artist A - Song One.mp3',
                  'pc': 'pc-1',
                  'sha1': 'aaa111',
                  'fs': 5000000,
                  'ico': 'mp3',
                  'play_long': 210,
                },
              ],
            }),
            200,
          );
        }
        if (cid == 'dir-1') {
          return http.Response(
            jsonEncode({
              'state': true,
              'code': 0,
              'count': 1,
              'data': [
                {
                  'fid': 'f-2',
                  'pid': 'dir-1',
                  'fc': '1',
                  'fn': 'Artist B - Song Two.flac',
                  'pc': 'pc-2',
                  'sha1': 'bbb222',
                  'fs': 35000000,
                  'ico': 'flac',
                  'play_long': 245,
                },
              ],
            }),
            200,
          );
        }
      }
      if (request.url.path == '/open/ufile/downurl') {
        final pickCode = request.bodyFields['pick_code'];
        final ua = request.headers['User-Agent'] ?? '';
        return http.Response(
          jsonEncode({
            'state': true,
            'code': 0,
            'data': {
              'f-2': {
                'file_name': 'Artist B - Song Two.flac',
                'file_size': 35000000,
                'pick_code': pickCode,
                'url': {
                  'url':
                      'https://cdn.115.com/media/f-2?ua=${Uri.encodeComponent(ua)}',
                },
              },
            },
          }),
          200,
        );
      }
      return http.Response('not found', 404);
    });

    final store = InMemoryTokenStore(
      const AuthTokens(accessToken: 'acc', refreshToken: 'ref'),
    );
    final client = Open115Client(
      httpClient: mockHttp,
      minRequestInterval: Duration.zero,
    );
    final session = AuthSession(tokenStore: store, client: client);
    await session.restore();

    final gateway = Open115Gateway(authSession: session, client: client);
    final tracks = await gateway.listTracks('0');

    expect(tracks.length, 2);
    expect(tracks[0].id, '115:f-1');
    expect(tracks[0].artist, 'Artist A');
    expect(tracks[0].title, 'Song One');
    expect(tracks[1].id, '115:f-2');
    expect(tracks[1].isLossless, isTrue);
    expect(tracks[1].filePath, '/Lossless/Artist B - Song Two.flac');

    final source = await gateway.resolvePlayback('115:f-2');
    expect(source.trackId, '115:f-2');
    expect(source.headers['User-Agent'], Open115Config.defaultUserAgent);
    expect(source.uri.host, 'cdn.115.com');
  });
}
