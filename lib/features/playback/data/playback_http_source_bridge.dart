import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import '../domain/playback_source.dart';

/// Owns short-lived loopback URLs whose upstream headers are occurrence-local.
///
/// libmpv sees only unique, credential-free local URLs. This avoids media_kit's
/// URI-global header cache when two occurrences need different signed sources.
/// Neither upstream URLs nor headers are persisted or included in errors.
final class PlaybackHttpSourceBridge {
  PlaybackHttpSourceBridge({
    DateTime Function()? clock,
    HttpClient Function()? clientFactory,
    this.requestTimeout = const Duration(seconds: 30),
    this.refreshSafetyWindow = const Duration(seconds: 30),
    this.maxConcurrentRequests = 8,
    this.maxRequestsPerLease = 4,
    this.maxLeases = 8,
    this.maxRedirects = 5,
  }) : _clock = clock ?? DateTime.now,
       _clientFactory = clientFactory ?? HttpClient.new {
    if (requestTimeout <= Duration.zero ||
        refreshSafetyWindow < Duration.zero ||
        maxConcurrentRequests < 1 ||
        maxRequestsPerLease < 1 ||
        maxLeases < 1 ||
        maxRedirects < 0 ||
        maxRedirects > 10) {
      throw ArgumentError('Invalid playback HTTP bridge limits');
    }
  }

  final DateTime Function() _clock;
  final HttpClient Function() _clientFactory;
  final Duration requestTimeout;
  final Duration refreshSafetyWindow;
  final int maxConcurrentRequests;
  final int maxRequestsPerLease;
  final int maxLeases;
  final int maxRedirects;
  final _random = Random.secure();
  final _leases = <String, PlaybackHttpSourceLease>{};
  final _handlers = <Future<void>>{};
  Future<HttpServer>? _starting;
  HttpServer? _server;
  StreamSubscription<HttpRequest>? _subscription;
  Future<void>? _closing;
  bool _closed = false;
  int _activeRequests = 0;

  /// Registers a source without opening it or requesting audio bytes.
  Future<PlaybackHttpSourceLease> open(
    PlaybackSource source, {
    Future<PlaybackSource> Function(bool forceRefresh)? resolveSource,
    bool Function()? isCurrent,
  }) async {
    _checkOpen();
    _validateSource(source);
    if (!_predicate(isCurrent)) throw const PlaybackHttpBridgeException();
    final server = await (_starting ??= _start());
    _checkOpen();
    if (!_predicate(isCurrent) || _leases.length >= maxLeases) {
      throw const PlaybackHttpBridgeException();
    }
    String token;
    do {
      token = base64Url
          .encode(List.generate(32, (_) => _random.nextInt(256)))
          .replaceAll('=', '');
    } while (_leases.containsKey(token));
    final lease = PlaybackHttpSourceLease._(
      this,
      token,
      source,
      Uri.http('127.0.0.1:${server.port}', '/audio/$token'),
      resolveSource,
      isCurrent,
    );
    _leases[token] = lease;
    return lease;
  }

  Future<HttpServer> _start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    if (_closed) {
      await server.close(force: true);
      throw const PlaybackHttpBridgeException();
    }
    _server = server;
    server.idleTimeout = requestTimeout;
    _subscription = server.listen((request) {
      late final Future<void> handler;
      handler = _serve(request).whenComplete(() => _handlers.remove(handler));
      _handlers.add(handler);
      unawaited(handler.catchError((Object _, StackTrace _) {}));
    }, onError: (Object _, StackTrace _) {});
    return server;
  }

  void _checkOpen() {
    if (_closed) throw const PlaybackHttpBridgeException();
  }

  static bool _predicate(bool Function()? predicate) {
    try {
      return predicate?.call() ?? true;
    } catch (_) {
      return false;
    }
  }

  static void _validateSource(PlaybackSource source) {
    _validateUri(source.uri);
    if (source.trackId.isEmpty || source.headers.length > 64) {
      throw const PlaybackHttpBridgeException();
    }
    var total = 0;
    for (final header in source.headers.entries) {
      total += header.key.length + header.value.length;
      if (!RegExp(r"^[!#$%&'*+.^_`|~0-9A-Za-z-]+$").hasMatch(header.key) ||
          header.value.contains('\r') ||
          header.value.contains('\n') ||
          header.value.length > 8192 ||
          total > 32768) {
        throw const PlaybackHttpBridgeException();
      }
    }
  }

  static void _validateUri(Uri uri) {
    if ((!uri.isScheme('http') && !uri.isScheme('https')) ||
        !uri.hasAuthority ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasFragment) {
      throw const PlaybackHttpBridgeException();
    }
  }

  Future<void> _serve(HttpRequest request) async {
    _BridgeTransfer? transfer;
    try {
      if (_closed ||
          !(request.connectionInfo?.remoteAddress.isLoopback ?? false)) {
        throw const _BridgeStatus(HttpStatus.gone);
      }
      if (request.method != 'GET' && request.method != 'HEAD') {
        throw const _BridgeStatus(HttpStatus.methodNotAllowed);
      }
      if (request.contentLength > 0 ||
          request.headers[HttpHeaders.transferEncodingHeader] != null ||
          request.uri.hasQuery ||
          request.uri.pathSegments.length != 2 ||
          request.uri.pathSegments.first != 'audio') {
        throw const _BridgeStatus(HttpStatus.badRequest);
      }
      final lease = _leases[request.uri.pathSegments.last];
      if (lease == null || !lease._isCurrent) {
        throw const _BridgeStatus(HttpStatus.gone);
      }
      final range = _Range.parse(
        _singleHeader(request, HttpHeaders.rangeHeader),
      );
      final ifRange = _singleHeader(request, HttpHeaders.ifRangeHeader);
      if (ifRange != null && (range == null || !_validIfRange(ifRange))) {
        throw const _BridgeStatus(HttpStatus.badRequest);
      }
      if (_activeRequests >= maxConcurrentRequests ||
          lease._transfers.length >= maxRequestsPerLease) {
        throw const _BridgeStatus(HttpStatus.serviceUnavailable);
      }
      transfer = _BridgeTransfer(request);
      lease._transfers.add(transfer);
      _activeRequests++;
      await _forward(lease, transfer, range, ifRange);
    } on _BridgeStatus catch (error) {
      await _sendError(request, error.status);
    } catch (_) {
      // Transport/resolver errors can carry signed URLs. Never echo them.
      await _sendError(request, HttpStatus.badGateway);
    } finally {
      if (transfer != null) {
        _activeRequests--;
        for (final lease in _leases.values) {
          lease._transfers.remove(transfer);
        }
        transfer.client?.close(force: true);
      }
    }
  }

  static String? _singleHeader(HttpRequest request, String name) {
    final values = request.headers[name];
    if (values == null) return null;
    if (values.length != 1 || values.single.length > 1024) {
      throw const _BridgeStatus(HttpStatus.badRequest);
    }
    return values.single;
  }

  static bool _validIfRange(String value) {
    if (RegExp(r'^"[^"\r\n]*"$').hasMatch(value)) return true;
    try {
      HttpDate.parse(value);
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<T> _await<T>(PlaybackHttpSourceLease lease, Future<T> operation) =>
      Future.any([
        operation.timeout(requestTimeout),
        lease._revoked.future.then<T>(
          (_) => throw const _BridgeStatus(HttpStatus.gone),
        ),
      ]);

  void _checkLease(PlaybackHttpSourceLease lease) {
    if (_closed || !lease._isCurrent) {
      throw const _BridgeStatus(HttpStatus.gone);
    }
  }

  Future<PlaybackSource> _currentSource(PlaybackHttpSourceLease lease) async {
    _checkLease(lease);
    final expiry = lease._source.expiresAt;
    if (expiry != null && !expiry.isAfter(_clock().add(refreshSafetyWindow))) {
      await _refresh(lease);
    }
    _checkLease(lease);
    return lease._source;
  }

  Future<void> _refresh(PlaybackHttpSourceLease lease) {
    _checkLease(lease);
    if (lease._refreshing case final pending?) return pending;
    final resolver = lease._resolveSource;
    if (resolver == null) throw const PlaybackHttpBridgeException();
    final pending = () async {
      final source = await _await(lease, Future.sync(() => resolver(true)));
      _checkLease(lease);
      _validateSource(source);
      if (source.trackId != lease.trackId ||
          (lease._source.uri.isScheme('https') &&
              source.uri.isScheme('http')) ||
          (source.expiresAt != null && !source.expiresAt!.isAfter(_clock()))) {
        throw const PlaybackHttpBridgeException();
      }
      lease._source = source;
    }();
    lease._refreshing = pending;
    unawaited(
      pending.then<void>(
        (_) {
          if (identical(lease._refreshing, pending)) lease._refreshing = null;
        },
        onError: (Object _, StackTrace _) {
          if (identical(lease._refreshing, pending)) lease._refreshing = null;
        },
      ),
    );
    return pending;
  }

  static const _blockedRequestHeaders = {
    'host',
    'connection',
    'content-length',
    'transfer-encoding',
    'upgrade',
    'proxy-authorization',
    'proxy-connection',
    'te',
    'trailer',
  };
  static const _crossOriginHeaders = {
    'user-agent',
    'accept',
    'accept-language',
    'accept-encoding',
    'range',
    'if-range',
    'if-none-match',
    'if-modified-since',
  };

  Future<HttpClientResponse> _request(
    PlaybackHttpSourceLease lease,
    _BridgeTransfer transfer,
    PlaybackSource source,
    _Range? range,
    String? ifRange,
  ) async {
    var uri = source.uri;
    var headers = <String, String>{
      for (final entry in source.headers.entries)
        if (!_blockedRequestHeaders.contains(entry.key.toLowerCase()) &&
            entry.key.toLowerCase() != HttpHeaders.rangeHeader &&
            entry.key.toLowerCase() != HttpHeaders.ifRangeHeader)
          entry.key.toLowerCase(): entry.value,
      HttpHeaders.acceptEncodingHeader: 'identity',
      if (range != null) HttpHeaders.rangeHeader: range.header,
    };
    if (ifRange != null) headers[HttpHeaders.ifRangeHeader] = ifRange;
    final seen = <Uri>{};
    for (var redirects = 0; ; redirects++) {
      _checkLease(lease);
      if (!seen.add(uri)) throw const PlaybackHttpBridgeException();
      final client = _clientFactory()
        ..autoUncompress = false
        ..connectionTimeout = requestTimeout
        ..idleTimeout = requestTimeout;
      transfer.client?.close(force: true);
      transfer.client = client;
      final upstream = await _await(
        lease,
        client.openUrl(transfer.request.method, uri),
      );
      transfer.upstream = upstream;
      _checkLease(lease);
      upstream.followRedirects = false;
      for (final entry in headers.entries) {
        upstream.headers.set(entry.key, entry.value);
      }
      final response = await _await(lease, upstream.close());
      _checkLease(lease);
      if (!const {301, 302, 303, 307, 308}.contains(response.statusCode)) {
        return response;
      }
      if (redirects >= maxRedirects) throw const PlaybackHttpBridgeException();
      final locations = response.headers[HttpHeaders.locationHeader];
      if (locations == null || locations.length != 1) {
        throw const PlaybackHttpBridgeException();
      }
      final next = uri.resolve(locations.single);
      _validateUri(next);
      if (uri.isScheme('https') && next.isScheme('http')) {
        throw const PlaybackHttpBridgeException();
      }
      if (uri.scheme != next.scheme ||
          uri.host != next.host ||
          uri.port != next.port) {
        headers = {
          for (final entry in headers.entries)
            if (_crossOriginHeaders.contains(entry.key)) entry.key: entry.value,
        };
      }
      uri = next;
    }
  }

  Future<void> _forward(
    PlaybackHttpSourceLease lease,
    _BridgeTransfer transfer,
    _Range? range,
    String? ifRange,
  ) async {
    var source = await _currentSource(lease);
    var response = await _request(lease, transfer, source, range, ifRange);
    if ((response.statusCode == 401 || response.statusCode == 403) &&
        lease._resolveSource != null) {
      // A concurrent request may already have refreshed this exact source.
      transfer.client?.close(force: true);
      if (identical(lease._source, source)) await _refresh(lease);
      _checkLease(lease);
      source = lease._source;
      response = await _request(lease, transfer, source, range, ifRange);
    }
    _checkLease(lease);
    final downstream = transfer.request.response;
    if (response.statusCode >= 400) {
      if (response.statusCode == HttpStatus.requestedRangeNotSatisfiable) {
        final contentRange = response.headers.value(
          HttpHeaders.contentRangeHeader,
        );
        if (contentRange != null &&
            RegExp(r'^bytes \*/\d+$').hasMatch(contentRange)) {
          downstream.headers.set(HttpHeaders.contentRangeHeader, contentRange);
        }
      }
      throw _BridgeStatus(response.statusCode);
    }
    if (response.statusCode != 200 && response.statusCode != 206) {
      throw const PlaybackHttpBridgeException();
    }
    final encoding = response.headers.value(HttpHeaders.contentEncodingHeader);
    if (encoding != null && encoding.toLowerCase() != 'identity') {
      throw const PlaybackHttpBridgeException();
    }
    final type = response.headers.contentType?.mimeType.toLowerCase();
    if (type != null &&
        (type.startsWith('text/') ||
            type.contains('json') ||
            type.contains('xml'))) {
      throw const PlaybackHttpBridgeException();
    }
    if (response.statusCode == 206) {
      range?.validateResponse(response);
      if (range == null) throw const PlaybackHttpBridgeException();
    }
    downstream.statusCode = response.statusCode;
    downstream.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
    for (final name in const [
      HttpHeaders.contentTypeHeader,
      HttpHeaders.contentRangeHeader,
      HttpHeaders.acceptRangesHeader,
      HttpHeaders.etagHeader,
      HttpHeaders.lastModifiedHeader,
    ]) {
      final value = response.headers[name];
      if (value != null) downstream.headers.set(name, value);
    }
    downstream.contentLength = response.contentLength;
    // HttpResponse.flush() flushes the IOSink but can leave small chunks in
    // dart:io's separate HTTP output buffer. Forward them immediately so a
    // decoder waiting for its first bytes does not deadlock on a slow source.
    downstream.bufferOutput = false;
    if (transfer.request.method == 'HEAD') {
      await _await(lease, downstream.close());
      return;
    }
    // Stream timeout covers stalled upstream reads; flush supplies downstream
    // backpressure and its timeout covers a native consumer that stopped reading.
    final body = StreamIterator<List<int>>(response);
    try {
      while (await _await(lease, body.moveNext())) {
        _checkLease(lease);
        downstream.add(body.current);
        await _await(lease, downstream.flush());
      }
    } finally {
      await body.cancel();
    }
    _checkLease(lease);
    await _await(lease, downstream.close());
  }

  Future<void> _sendError(HttpRequest request, int status) async {
    final response = request.response;
    try {
      response.statusCode = status;
      response.persistentConnection = false;
      response.headers.contentType = ContentType.text;
      response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
      if (request.method != 'HEAD') response.write('Audio source unavailable');
      await response.close().timeout(const Duration(seconds: 1));
    } catch (_) {
      // Headers may already have been sent: terminate the partial response,
      // rather than appending a text error into an audio stream.
      await _destroyResponse(response);
    }
  }

  static Future<void> _destroyResponse(HttpResponse response) async {
    try {
      // detachSocket is forbidden after headers have been sent. A deadline
      // destroys the connection even while an audio body or flush is pending.
      // Revocation and the forwarding handler can arrive here together. Do
      // not restart an existing abort timer and let a competing sink close
      // finalize a chunked body before that timer fires.
      if (response.deadline != Duration.zero) response.deadline = Duration.zero;
      // Let the deadline destroy the socket before closing the sink, so an
      // unknown-length body cannot be finalized as a successful response.
      await Future<void>.delayed(Duration.zero);
      await response.close().timeout(const Duration(seconds: 1));
    } catch (_) {}
  }

  Future<void> close() {
    if (_closing != null) return _closing!;
    _closed = true;
    return _closing = () async {
      final leases = _leases.values.toList();
      await Future.wait(leases.map((lease) => lease.close()));
      try {
        await _starting;
      } catch (_) {}
      await _server?.close(force: true);
      await _subscription?.cancel();
      await Future.wait(_handlers.toList());
    }();
  }
}

final class PlaybackHttpSourceLease {
  PlaybackHttpSourceLease._(
    this._owner,
    this._token,
    this._source,
    this.uri,
    this._resolveSource,
    this._current,
  );

  final PlaybackHttpSourceBridge _owner;
  final String _token;
  PlaybackSource _source;
  final Uri uri;
  final Future<PlaybackSource> Function(bool forceRefresh)? _resolveSource;
  final bool Function()? _current;
  final _revoked = Completer<void>();
  final _transfers = <_BridgeTransfer>{};
  Future<void>? _refreshing;
  Future<void>? _closing;
  bool _closed = false;

  String get trackId => _source.trackId;
  bool get _isCurrent =>
      !_closed && PlaybackHttpSourceBridge._predicate(_current);

  /// Revokes access synchronously; outstanding network work is then destroyed.
  Future<void> close() {
    if (_closing != null) return _closing!;
    _closed = true;
    _owner._leases.remove(_token);
    _revoked.complete();
    final transfers = _transfers.toList();
    _transfers.clear();
    for (final transfer in transfers) {
      transfer.upstream?.abort(const PlaybackHttpBridgeException());
      transfer.client?.close(force: true);
    }
    return _closing = Future.wait(
      transfers.map(
        (transfer) => PlaybackHttpSourceBridge._destroyResponse(
          transfer.request.response,
        ),
      ),
    ).then((_) {});
  }
}

/// Deliberately generic: transport exceptions can include signed source URLs.
final class PlaybackHttpBridgeException implements Exception {
  const PlaybackHttpBridgeException();
  @override
  String toString() => 'Playback HTTP source unavailable';
}

final class _BridgeStatus implements Exception {
  const _BridgeStatus(this.status);
  final int status;
}

final class _BridgeTransfer {
  _BridgeTransfer(this.request);
  final HttpRequest request;
  HttpClient? client;
  HttpClientRequest? upstream;
}

final class _Range {
  const _Range(this.header, this.start, this.end, this.suffix);
  final String header;
  final int? start;
  final int? end;
  final int? suffix;

  static _Range? parse(String? header) {
    if (header == null) return null;
    final match = RegExp(r'^bytes=(\d*)-(\d*)$').firstMatch(header);
    if (match == null || (match[1]!.isEmpty && match[2]!.isEmpty)) {
      throw const _BridgeStatus(HttpStatus.badRequest);
    }
    final start = match[1]!.isEmpty ? null : int.tryParse(match[1]!);
    final end = match[2]!.isEmpty ? null : int.tryParse(match[2]!);
    if ((match[1]!.isNotEmpty && start == null) ||
        (match[2]!.isNotEmpty && end == null) ||
        (start == null && (end == null || end <= 0)) ||
        (start != null && end != null && end < start)) {
      throw const _BridgeStatus(HttpStatus.badRequest);
    }
    return _Range(
      header,
      start,
      start == null ? null : end,
      start == null ? end : null,
    );
  }

  void validateResponse(HttpClientResponse response) {
    final header = response.headers.value(HttpHeaders.contentRangeHeader);
    final match = header == null
        ? null
        : RegExp(r'^bytes (\d+)-(\d+)/(\d+|\*)$').firstMatch(header);
    if (match == null) throw const PlaybackHttpBridgeException();
    final first = int.tryParse(match[1]!);
    final last = int.tryParse(match[2]!);
    final total = match[3] == '*' ? null : int.tryParse(match[3]!);
    if (first == null ||
        last == null ||
        last < first ||
        (match[3] != '*' && total == null) ||
        (total != null && last >= total) ||
        (start != null && first != start) ||
        (end != null && last > end!) ||
        (suffix != null && last - first + 1 > suffix!) ||
        (suffix != null &&
            total != null &&
            (last != total - 1 || first != max(0, total - suffix!))) ||
        (response.contentLength >= 0 &&
            response.contentLength != last - first + 1)) {
      throw const PlaybackHttpBridgeException();
    }
  }
}
