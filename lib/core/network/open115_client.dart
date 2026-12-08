import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;

import '../auth/auth_tokens.dart';
import '../auth/cloud115_user.dart';
import 'open115_config.dart';
import 'open115_exception.dart';
import 'open115_models.dart';
import 'cloud115_content_identity.dart';

/// Low-level HTTP client implementing the 115 OpenAPI protocol.
class Open115Client {
  Open115Client({
    http.Client? httpClient,
    this.userAgent = Open115Config.defaultUserAgent,
    this.minRequestInterval = const Duration(milliseconds: 500),
    this.requestTimeout = const Duration(seconds: 20),
  }) : _httpClient = httpClient ?? http.Client(),
       _ownsHttpClient = httpClient == null;

  final http.Client _httpClient;
  final bool _ownsHttpClient;
  final String userAgent;
  final Duration minRequestInterval;
  final Duration requestTimeout;

  DateTime _lastRateLimitedRequest = DateTime.fromMillisecondsSinceEpoch(0);
  Future<void> _rateLimitQueue = Future<void>.value();

  static const _verifierCharset =
      'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~';

  /// Generates a 64-character PKCE `code_verifier`.
  static String generateCodeVerifier([int length = 64]) {
    final random = Random.secure();
    final buffer = StringBuffer();
    for (var i = 0; i < length; i++) {
      buffer.write(_verifierCharset[random.nextInt(_verifierCharset.length)]);
    }
    return buffer.toString();
  }

  /// Computes 115 OpenAPI PKCE `code_challenge = base64_encode(sha256(verifier))`.
  static String computeCodeChallenge(String codeVerifier) {
    final digest = sha256.convert(utf8.encode(codeVerifier));
    return base64.encode(digest.bytes);
  }

  Future<Open115DeviceCode> authDeviceCode({
    String clientId = Open115Config.defaultAppId,
    String? codeVerifier,
  }) async {
    final effectiveClientId = clientId.trim().isEmpty
        ? Open115Config.defaultAppId
        : clientId.trim();
    final verifier = codeVerifier ?? generateCodeVerifier();
    final challenge = computeCodeChallenge(verifier);

    final data = await _passportRequest(
      Uri.parse(Open115Config.authDeviceCodeUrl),
      method: 'POST',
      formBody: {
        'client_id': effectiveClientId,
        'code_challenge': challenge,
        'code_challenge_method': 'sha256',
      },
    );

    if (data is! Map<String, dynamic>) {
      throw const Open115Exception(
        kind: Open115ErrorKind.apiError,
        message: '115 授权响应缺少二维码数据',
      );
    }

    final uid = (data['uid']?.toString() ?? '').trim();
    final qrcode = (data['qrcode']?.toString() ?? '').trim();
    final sign = (data['sign']?.toString() ?? '').trim();
    final time = _parseInt(data['time']);
    if (uid.isEmpty || qrcode.isEmpty || sign.isEmpty) {
      throw const Open115Exception(
        kind: Open115ErrorKind.apiError,
        message: '115 授权二维码返回不完整',
      );
    }

    return Open115DeviceCode(
      uid: uid,
      time: time,
      qrCodeContent: qrcode,
      sign: sign,
      codeVerifier: verifier,
    );
  }

  Future<Open115QrStatus> qrCodeStatus({
    required String uid,
    required int time,
    required String sign,
  }) async {
    final uri = Uri.parse(Open115Config.qrCodeStatusUrl).replace(
      queryParameters: {
        'uid': uid,
        'time': '$time',
        'sign': sign,
        '_': '${DateTime.now().millisecondsSinceEpoch}',
      },
    );

    try {
      final data = await _passportRequest(
        uri,
        method: 'GET',
        timeout: const Duration(seconds: 25),
      );
      if (data is Map<String, dynamic>) {
        final status = _parseInt(data['status']);
        final msg = (data['msg']?.toString() ?? '').trim();
        return Open115QrStatus.fromCode(status, msg);
      }
      return Open115QrStatus.fromCode(0);
    } on Open115Exception catch (error) {
      // Long-polling status endpoint may time out when waiting for a scan.
      if (error.kind == Open115ErrorKind.network &&
          error.message.contains('超时')) {
        return Open115QrStatus.fromCode(0, '等待扫码');
      }
      rethrow;
    }
  }

  Future<AuthTokens> deviceCodeToToken({
    required String uid,
    required String codeVerifier,
  }) async {
    final data = await _passportRequest(
      Uri.parse(Open115Config.deviceCodeToTokenUrl),
      method: 'POST',
      formBody: {'uid': uid, 'code_verifier': codeVerifier},
    );
    return _parseTokenResponse(data);
  }

  Future<AuthTokens> refreshToken(String refreshToken) async {
    final data = await _passportRequest(
      Uri.parse(Open115Config.refreshTokenUrl),
      method: 'POST',
      formBody: {'refresh_token': refreshToken},
    );
    return _parseTokenResponse(data);
  }

  Future<Cloud115User> getUserInfo(String accessToken) async {
    final json = await _authApiRequest(
      Uri.parse(Open115Config.userInfoUrl),
      method: 'GET',
      accessToken: accessToken,
      rateLimit: false,
    );
    final data = json['data'];
    if (data is! Map<String, dynamic>) {
      throw const Open115Exception(
        kind: Open115ErrorKind.apiError,
        message: '115 用户信息响应无效',
      );
    }
    return Cloud115User.fromJson(data);
  }

  Future<Open115FilePage> getFiles({
    required String accessToken,
    String cid = '0',
    int limit = 200,
    int offset = 0,
    bool asc = true,
    String orderBy = 'file_name',
    bool showDir = true,
    String type = '',
  }) async {
    final clampedLimit = limit.clamp(1, 1150);
    final query = <String, String>{
      'cid': cid,
      'limit': '$clampedLimit',
      'offset': '$offset',
      'asc': asc ? '1' : '0',
      'o': orderBy,
      'custom_order': '0',
      'stdir': showDir ? '1' : '0',
      'star': '0',
      'cur': '0',
      'show_dir': showDir ? '1' : '0',
      if (type.isNotEmpty) 'type': type,
    };

    final json = await _authApiRequest(
      Uri.parse(Open115Config.listFilesUrl).replace(queryParameters: query),
      method: 'GET',
      accessToken: accessToken,
      rateLimit: true,
    );

    final rawList = json['data'];
    final items = <Open115FileItem>[];
    if (rawList is List) {
      for (final entry in rawList) {
        if (entry is Map<String, dynamic>) {
          items.add(Open115FileItem.fromListJson(entry));
        }
      }
    }

    return Open115FilePage(
      items: items,
      totalCount: _parseInt(json['count']),
      offset: _parseInt(json['offset'], fallback: offset),
      limit: _parseInt(json['limit'], fallback: clampedLimit),
    );
  }

  Future<Open115FileItem> getFolderInfo({
    required String accessToken,
    required String fileId,
  }) async {
    final json = await _authApiRequest(
      Uri.parse(Open115Config.folderInfoUrl)
          .replace(queryParameters: {'file_id': fileId}),
      method: 'GET',
      accessToken: accessToken,
      rateLimit: true,
    );

    final data = json['data'];
    if (data is List) {
      if (data.isEmpty || data.first is! Map<String, dynamic>) {
        throw const Open115Exception(
          kind: Open115ErrorKind.notFound,
          message: '找不到对应的 115 文件或目录',
          code: 430004,
        );
      }
      return Open115FileItem.fromFolderInfoJson(
        data.first as Map<String, dynamic>,
      );
    }
    if (data is Map<String, dynamic>) {
      return Open115FileItem.fromFolderInfoJson(data);
    }
    throw const Open115Exception(
      kind: Open115ErrorKind.notFound,
      message: '找不到对应的 115 文件或目录',
    );
  }

  /// A new authenticated metadata request with strict content fields. Never
  /// calls the tolerant list/tag parser or accepts a pick code from storage.
  Future<Cloud115FileContent> getFreshFileContent({
    required String accessToken,
    required String fileId,
  }) async {
    final json = await _authApiRequest(
      Uri.parse(Open115Config.folderInfoUrl)
          .replace(queryParameters: {'file_id': fileId}),
      method: 'GET',
      accessToken: accessToken,
      rateLimit: true,
    );
    final raw = json['data'];
    final Object? record = raw is List && raw.length == 1 ? raw.single : raw;
    try {
      return Cloud115FileContent.fromFolderInfoJson(
        record,
        expectedFileId: fileId,
      );
    } on FormatException {
      throw const Open115Exception(
        kind: Open115ErrorKind.apiError,
        message: '115 未返回可验证的完整文件内容信息',
      );
    }
  }

  Future<Open115FilePage> searchFiles({
    required String accessToken,
    required String keyword,
    String cid = '0',
    int limit = 100,
    int offset = 0,
    String type = '3',
  }) async {
    final query = <String, String>{
      'search_value': keyword,
      'limit': '${limit.clamp(1, 200)}',
      'offset': '$offset',
      'cid': cid,
      'fc': '2',
      if (type.isNotEmpty) 'type': type,
    };
    final json = await _authApiRequest(
      Uri.parse(Open115Config.searchFilesUrl).replace(queryParameters: query),
      method: 'GET',
      accessToken: accessToken,
      rateLimit: true,
    );

    final rawList = json['data'];
    final items = <Open115FileItem>[];
    if (rawList is List) {
      for (final entry in rawList) {
        if (entry is Map<String, dynamic>) {
          items.add(Open115FileItem.fromSearchJson(entry));
        }
      }
    }

    return Open115FilePage(
      items: items,
      totalCount: _parseInt(json['count']),
      offset: _parseInt(json['offset'], fallback: offset),
      limit: _parseInt(json['limit'], fallback: limit),
    );
  }

  /// Resolves a short-lived direct download URL bound to [ua].
  Future<Open115DownloadInfo> getDownloadUrl({
    required String accessToken,
    required String pickCode,
    String? expectedFileId,
    String? ua,
  }) async {
    final effectiveUa = (ua == null || ua.trim().isEmpty)
        ? userAgent
        : ua.trim();
    final json = await _authApiRequest(
      Uri.parse(Open115Config.downloadUrl),
      method: 'POST',
      accessToken: accessToken,
      formBody: {'pick_code': pickCode},
      extraHeaders: {'User-Agent': effectiveUa},
      // Prioritize playback URL resolution without waiting behind scan queue.
      rateLimit: false,
    );

    final data = json['data'];
    if (data is! Map<String, dynamic> || data.isEmpty) {
      throw const Open115Exception(
        kind: Open115ErrorKind.notFound,
        message: '未获取到可用的 115 媒体下载地址',
      );
    }

    MapEntry<String, dynamic>? selected;
    if (expectedFileId != null && data.containsKey(expectedFileId)) {
      selected = MapEntry(expectedFileId, data[expectedFileId]);
    } else {
      selected = data.entries.first;
    }

    final entry = selected.value;
    if (entry is! Map<String, dynamic>) {
      throw const Open115Exception(
        kind: Open115ErrorKind.apiError,
        message: '115 下载地址响应格式无效',
      );
    }

    final urlField = entry['url'];
    String rawUrl = '';
    if (urlField is Map) {
      rawUrl = (urlField['url']?.toString() ?? '').trim();
    } else if (urlField is String) {
      rawUrl = urlField.trim();
    }

    final parsedUri = Uri.tryParse(rawUrl);
    if (parsedUri == null || !parsedUri.hasScheme) {
      throw const Open115Exception(
        kind: Open115ErrorKind.notFound,
        message: '115 返回的下载地址为空或无效',
      );
    }

    return Open115DownloadInfo(
      fileId: selected.key,
      fileName: (entry['file_name']?.toString() ?? '').trim(),
      fileSize: _parseInt(entry['file_size']),
      pickCode: (entry['pick_code']?.toString() ?? pickCode).trim(),
      url: parsedUri,
      userAgent: effectiveUa,
    );
  }

  Future<Object?> _passportRequest(
    Uri uri, {
    required String method,
    Map<String, String>? formBody,
    Duration? timeout,
  }) async {
    final response = await _send(
      uri,
      method: method,
      headers: {'User-Agent': userAgent, 'Accept': 'application/json'},
      formBody: formBody,
      timeout: timeout ?? requestTimeout,
    );

    final decoded = _decodeJson(response);
    final code = _parseInt(decoded['code']);
    final errno = _parseInt(decoded['errno']);
    final error = (decoded['error']?.toString() ?? '').trim();
    final message = (decoded['message']?.toString() ?? '').trim();

    if (code != 0) {
      throw Open115Exception(
        kind: _classifyErrorCode(code, message),
        message: message.isNotEmpty ? message : '115 认证接口返回错误 (code: $code)',
        code: code,
        httpStatus: response.statusCode,
      );
    }
    if (error.isNotEmpty || errno != 0) {
      throw Open115Exception(
        kind: _classifyErrorCode(errno, error),
        message: error.isNotEmpty ? error : '115 认证错误 (errno: $errno)',
        code: errno,
        httpStatus: response.statusCode,
      );
    }
    return decoded['data'];
  }

  Future<Map<String, dynamic>> _authApiRequest(
    Uri uri, {
    required String method,
    required String accessToken,
    Map<String, String>? formBody,
    Map<String, String>? extraHeaders,
    required bool rateLimit,
  }) async {
    if (rateLimit && minRequestInterval > Duration.zero) {
      await _waitRateLimit();
    }

    final headers = <String, String>{
      'User-Agent': userAgent,
      'Accept': 'application/json',
      if (accessToken.isNotEmpty) 'Authorization': 'Bearer $accessToken',
      ...?extraHeaders,
    };

    final response = await _send(
      uri,
      method: method,
      headers: headers,
      formBody: formBody,
      timeout: requestTimeout,
    );

    final decoded = _decodeJson(response);
    final state = decoded['state'];
    final ok = state == true || state == 1 || state == '1';
    if (!ok) {
      final code = _parseInt(decoded['code']);
      final message = (decoded['message']?.toString() ?? '').trim();
      throw Open115Exception(
        kind: _classifyErrorCode(code, message, response.statusCode),
        message: message.isNotEmpty ? message : '115 接口请求失败 (code: $code)',
        code: code,
        httpStatus: response.statusCode,
      );
    }
    return decoded;
  }

  Future<http.Response> _send(
    Uri uri, {
    required String method,
    required Map<String, String> headers,
    Map<String, String>? formBody,
    required Duration timeout,
  }) async {
    try {
      final Future<http.Response> future;
      if (method == 'POST') {
        future = _httpClient.post(
          uri,
          headers: {
            ...headers,
            'Content-Type': 'application/x-www-form-urlencoded',
          },
          body: formBody,
        );
      } else {
        future = _httpClient.get(uri, headers: headers);
      }
      final response = await future.timeout(timeout);
      if (response.statusCode == 429) {
        throw const Open115Exception(
          kind: Open115ErrorKind.rateLimited,
          message: '115 请求过于频繁，请稍后重试',
          httpStatus: 429,
        );
      }
      if (response.statusCode >= 500) {
        throw Open115Exception(
          kind: Open115ErrorKind.network,
          message: '115 服务暂时不可用 (HTTP ${response.statusCode})',
          httpStatus: response.statusCode,
        );
      }
      return response;
    } on Open115Exception {
      rethrow;
    } on TimeoutException {
      throw const Open115Exception(
        kind: Open115ErrorKind.network,
        message: '请求 115 服务器超时，请检查网络连接',
      );
    } catch (error) {
      throw Open115Exception(
        kind: Open115ErrorKind.network,
        message: '网络请求失败：$error',
      );
    }
  }

  Map<String, dynamic> _decodeJson(http.Response response) {
    try {
      final body = utf8.decode(response.bodyBytes, allowMalformed: true);
      final decoded = jsonDecode(body);
      if (decoded is Map<String, dynamic>) {
        return decoded;
      }
      throw const Open115Exception(
        kind: Open115ErrorKind.apiError,
        message: '115 返回了非预期的数据结构',
      );
    } on Open115Exception {
      rethrow;
    } catch (error) {
      throw Open115Exception(
        kind: Open115ErrorKind.apiError,
        message: '解析 115 响应失败：$error',
        httpStatus: response.statusCode,
      );
    }
  }

  AuthTokens _parseTokenResponse(Object? data) {
    if (data is! Map<String, dynamic>) {
      throw const Open115Exception(
        kind: Open115ErrorKind.apiError,
        message: '115 令牌响应缺少 data 字段',
      );
    }
    final accessToken = (data['access_token']?.toString() ?? '').trim();
    final refreshToken = (data['refresh_token']?.toString() ?? '').trim();
    final expiresIn = _parseInt(data['expires_in']);
    if (accessToken.isEmpty && refreshToken.isEmpty) {
      throw const Open115Exception(
        kind: Open115ErrorKind.authExpired,
        message: '115 未返回有效的访问令牌',
      );
    }
    return AuthTokens(
      accessToken: accessToken,
      refreshToken: refreshToken,
      expiresAt: expiresIn > 0
          ? DateTime.now().add(Duration(seconds: expiresIn))
          : null,
    );
  }

  Future<void> _waitRateLimit() {
    final completer = Completer<void>();
    _rateLimitQueue = _rateLimitQueue.then((_) async {
      final now = DateTime.now();
      final elapsed = now.difference(_lastRateLimitedRequest);
      if (elapsed < minRequestInterval) {
        await Future<void>.delayed(minRequestInterval - elapsed);
      }
      _lastRateLimitedRequest = DateTime.now();
      completer.complete();
    });
    return completer.future;
  }

  Open115ErrorKind _classifyErrorCode(
    int code,
    String message, [
    int? httpStatus,
  ]) {
    if (httpStatus == 429 ||
        code == 4030001 ||
        message.contains('频繁') ||
        message.contains('限流')) {
      return Open115ErrorKind.rateLimited;
    }
    if (code == 99 || code.toString().startsWith('401') || httpStatus == 401) {
      return Open115ErrorKind.authExpired;
    }
    if (code == 430004 || message.contains('不存在')) {
      return Open115ErrorKind.notFound;
    }
    if (httpStatus == 403 || message.contains('权限')) {
      return Open115ErrorKind.permissionDenied;
    }
    return Open115ErrorKind.apiError;
  }

  static int _parseInt(Object? value, {int fallback = 0}) {
    if (value == null) return fallback;
    if (value is int) return value;
    if (value is num) return value.toInt();
    return int.tryParse(value.toString().trim()) ?? fallback;
  }

  void dispose() {
    if (_ownsHttpClient) {
      _httpClient.close();
    }
  }
}
