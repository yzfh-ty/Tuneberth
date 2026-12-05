import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:path/path.dart' as p;

typedef DesktopOpenRequest = Future<void> Function(List<String> paths);

/// An OS-file-lock owner and an authenticated, loopback-only request inbox.
///
/// The caller must make [directory] private to the current user before calling
/// [start]. The lock file is deliberately never deleted: deleting a locked file
/// on POSIX would allow a second owner to lock a different inode at that path.
/// A secondary exits only after the primary has initialized and handled its
/// request. A timeout after sending has an uncertain outcome, never permission
/// to silently start a second player.
final class DesktopInstance {
  DesktopInstance._(this.directory, this._lock, this._server, this._token) {
    _ready.future.ignore();
    _subscription = _server.listen(_accept, onError: (Object _) {});
  }

  static const metadataName = 'endpoint.json';
  static const lockName = 'instance.lock';
  static const maxPaths = 256;
  static const maxPathLength = 16384;
  static const maxRequestBytes = 256 * 1024;
  static const _maxActiveRequests = 32;
  static const _maxRememberedRequests = 128;

  final Directory directory;
  final RandomAccessFile _lock;
  final HttpServer _server;
  final String _token;
  final _ready = Completer<DesktopOpenRequest>();
  final _active = <Future<void>>{};
  final _requests = <String, _RequestResult>{};
  late final StreamSubscription<HttpRequest> _subscription;
  Future<void> _tail = Future.value();
  Future<void>? _draining;
  Future<void>? _closing;

  bool get isClosing => _draining != null || _closing != null;

  /// Returns null after successful forwarding, otherwise the new primary owner.
  /// [paths] must already be absolute and decoded by AudioFileArguments using
  /// the launching process's working directory, not the primary's directory.
  static Future<DesktopInstance?> start({
    required Directory directory,
    required List<String> paths,
    Duration startupTimeout = const Duration(seconds: 15),
    Duration requestTimeout = const Duration(minutes: 5),
    Future<void> Function(int processId)? onForwarding,
  }) async {
    _validatePaths(paths);
    if (await FileSystemEntity.type(directory.path, followLinks: false) !=
        FileSystemEntityType.directory) {
      throw const DesktopInstanceException('实例目录不可用，请检查应用数据目录。');
    }
    final lock = await File(p.join(directory.path, lockName))
        .open(mode: FileMode.append);
    var owned = false;
    var retained = false;
    var lockClosed = false;
    try {
      final requestId = _randomHex(16);
      final deadline = DateTime.now().add(startupTimeout);
      while (true) {
        try {
          await lock.lock(FileLock.exclusive);
          owned = true;
        } on FileSystemException {
          // Only possession of the OS lock can establish ownership. A missing
          // endpoint or an old PID alone is never a reason to launch again.
        }
        if (owned) {
          final server = await HttpServer.bind(
            InternetAddress.loopbackIPv4,
            0,
            shared: false,
          );
          server.idleTimeout = const Duration(seconds: 10);
          final owner = DesktopInstance._(
            directory,
            lock,
            server,
            _randomHex(32),
          );
          try {
            await owner._publish();
            retained = true;
            return owner;
          } catch (_) {
            try {
              await owner.close();
            } finally {
              lockClosed = true;
            }
            rethrow;
          }
        }
        final endpoint = await _readEndpoint(directory);
        if (endpoint != null) {
          try {
            if (onForwarding != null) {
              try {
                await onForwarding(endpoint.processId)
                    .timeout(const Duration(seconds: 1));
              } catch (_) {
                // Foreground privileges are best effort. They must never turn
                // a successfully imported request into a duplicate retry.
              }
            }
            final handled = await _forward(
              endpoint,
              requestId,
              paths,
              requestTimeout,
            );
            if (handled) return null;
          } on SocketException {
            // The lock may belong to an owner still starting or shutting down.
          } on HttpException {
            // A dead owner can leave a stale endpoint, but not its OS lock.
          }
        }
        if (!DateTime.now().isBefore(deadline)) {
          throw const DesktopInstanceException(
            '另一个听泊窗口正在启动或退出，暂时无法转交文件。请检查原窗口后重试。',
          );
        }
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    } finally {
      if (!retained && !lockClosed) {
        try {
          if (owned) await lock.unlock();
        } finally {
          await lock.close();
        }
      }
    }
  }

  /// Connect only after the production dependencies exist. Pending requests
  /// remain unacknowledged if initialization fails before this point.
  void attach(DesktopOpenRequest handler) {
    if (isClosing || _ready.isCompleted) {
      throw StateError('Desktop instance is already attached or closing.');
    }
    _ready.complete(handler);
  }

  Future<void> _publish() async {
    final file = File(p.join(directory.path, metadataName));
    final temporary = File('${file.path}.$_token.tmp');
    try {
      await temporary.writeAsString(
        jsonEncode({
          'version': 1,
          'port': _server.port,
          'token': _token,
          'pid': pid,
        }),
        flush: true,
      );
      if (await file.exists()) await file.delete();
      await temporary.rename(file.path);
    } finally {
      if (await temporary.exists()) await temporary.delete();
    }
  }

  static Future<_Endpoint?> _readEndpoint(Directory directory) async {
    try {
      final file = File(p.join(directory.path, metadataName));
      if (await file.length() > 2048) return null;
      final value = jsonDecode(await file.readAsString());
      if (value is! Map<String, dynamic> || value['version'] != 1) return null;
      final port = value['port'];
      final token = value['token'];
      final processId = value['pid'];
      if (port is! int || port < 1 || port > 65535) return null;
      if (token is! String || !RegExp(r'^[a-f0-9]{64}$').hasMatch(token)) {
        return null;
      }
      if (processId is! int || processId < 1) return null;
      return _Endpoint(port, token, processId);
    } on FileSystemException {
      return null;
    } on FormatException {
      return null;
    }
  }

  static Future<bool> _forward(
    _Endpoint endpoint,
    String id,
    List<String> paths,
    Duration timeout,
  ) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(milliseconds: 750)
      ..findProxy = (_) => 'DIRECT';
    var sent = false;
    try {
      return await (() async {
        final request = await client.postUrl(
          Uri.http('127.0.0.1:${endpoint.port}', '/v1/open'),
        );
        request.headers.set(
          HttpHeaders.authorizationHeader,
          'Bearer ${endpoint.token}',
        );
        request.headers.contentType = ContentType.json;
        request.write(jsonEncode({'version': 1, 'id': id, 'paths': paths}));
        sent = true;
        final response = await request.close();
        final body = await _boundedBody(response);
        if (response.statusCode == HttpStatus.serviceUnavailable) return false;
        if (response.statusCode != HttpStatus.ok) {
          throw const DesktopInstanceException('现有听泊窗口未能处理文件，请检查原窗口中的提示。');
        }
        final result = jsonDecode(utf8.decode(body));
        if (result is! Map<String, dynamic> ||
            result['id'] != id ||
            result['status'] != 'handled') {
          throw const DesktopInstanceException('文件转交结果无效，请检查现有听泊窗口。');
        }
        return true;
      })().timeout(timeout);
    } on TimeoutException {
      throw DesktopInstanceException(
        sent ? '现有听泊窗口仍可能正在处理这些文件，请先检查原窗口，避免重复打开。' : '连接现有听泊窗口超时，请检查原窗口后重试。',
      );
    } finally {
      client.close(force: true);
    }
  }

  void _accept(HttpRequest request) {
    if (isClosing || _active.length >= _maxActiveRequests) {
      unawaited(_respond(request, HttpStatus.serviceUnavailable));
      return;
    }
    final task = _handle(request);
    _active.add(task);
    unawaited(task.whenComplete(() => _active.remove(task)));
  }

  Future<void> _handle(HttpRequest request) async {
    try {
      if (request.method != 'POST' || request.uri.path != '/v1/open') {
        await _respond(request, HttpStatus.notFound);
        return;
      }
      if (request.connectionInfo?.remoteAddress.isLoopback != true ||
          request.headers.value('origin') != null ||
          request.headers.value(HttpHeaders.authorizationHeader) !=
              'Bearer $_token') {
        await _respond(request, HttpStatus.forbidden);
        return;
      }
      final bytes = await _boundedBody(request)
          .timeout(const Duration(seconds: 5));
      final value = jsonDecode(utf8.decode(bytes));
      if (value is! Map<String, dynamic> || value['version'] != 1) {
        throw const FormatException('Invalid request');
      }
      final id = value['id'];
      final paths = value['paths'];
      if (id is! String || !RegExp(r'^[a-f0-9]{32}$').hasMatch(id)) {
        throw const FormatException('Invalid request identity');
      }
      if (paths is! List || paths.any((value) => value is! String)) {
        throw const FormatException('Invalid paths');
      }
      final selected = List<String>.unmodifiable(paths.cast<String>());
      _validatePaths(selected);
      if (isClosing) {
        await _respond(request, HttpStatus.serviceUnavailable);
        return;
      }
      final previous = _requests[id];
      if (previous != null &&
          (previous.paths.length != selected.length ||
              List.generate(
                selected.length,
                (index) => previous.paths[index] == selected[index],
              ).contains(false))) {
        throw const FormatException('Request identity was reused');
      }
      final result = previous ?? _enqueue(id, selected);
      await result.future;
      await _respond(request, HttpStatus.ok, {
        'id': id,
        // This means the existing file-open workflow has finished its attempt,
        // including its user-visible notice, not that every file was readable.
        'status': 'handled',
      });
    } on FormatException {
      await _respond(request, HttpStatus.badRequest);
    } on ArgumentError {
      await _respond(request, HttpStatus.badRequest);
    } on TimeoutException {
      await _respond(request, HttpStatus.requestTimeout);
    } catch (_) {
      await _respond(request, HttpStatus.internalServerError);
    }
  }

  _RequestResult _enqueue(String id, List<String> paths) {
    while (_requests.length >= _maxRememberedRequests) {
      final completed = _requests.entries.where(
        (entry) => entry.value.completed,
      );
      if (completed.isEmpty) throw StateError('Desktop inbox is full.');
      _requests.remove(completed.first.key);
    }
    final result = _RequestResult(paths);
    _requests[id] = result;
    _tail = _tail.then((_) async {
      try {
        final handler = await _ready.future;
        await handler(paths);
        result.complete();
      } catch (error, stack) {
        result.completeError(error, stack);
      }
    });
    return result;
  }

  static void _validatePaths(List<String> paths) {
    if (paths.length > maxPaths ||
        paths.any(
          (path) =>
              path.isEmpty ||
              path.length > maxPathLength ||
              path.contains('\u0000') ||
              !p.isAbsolute(path),
        ) ||
        utf8.encode(jsonEncode(paths)).length > maxRequestBytes - 1024) {
      throw const FormatException('Invalid desktop audio paths');
    }
  }

  static Future<List<int>> _boundedBody(Stream<List<int>> stream) async {
    final bytes = <int>[];
    await for (final chunk in stream) {
      if (bytes.length + chunk.length > maxRequestBytes) {
        throw const FormatException('Desktop request is too large');
      }
      bytes.addAll(chunk);
    }
    return bytes;
  }

  static Future<void> _respond(
    HttpRequest request,
    int status, [
    Map<String, Object>? body,
  ]) async {
    try {
      request.response
        ..statusCode = status
        ..persistentConnection = false;
      if (body != null) {
        request.response.headers.contentType = ContentType.json;
        request.response.write(jsonEncode(body));
      }
      await request.response.close();
    } catch (_) {
      // A secondary may have timed out or exited; the queued operation remains
      // owned by this primary and must finish exactly once within this process.
    }
  }

  /// Revoke new requests and finish accepted work, while retaining the OS lock.
  /// The owner must keep this lease until its native players have disposed;
  /// otherwise a new launch could create a second player during slow teardown.
  Future<void> stopAcceptingAndDrain() => _draining ??= _drain();

  Future<void> _drain() async {
    if (!_ready.isCompleted) {
      _ready.completeError(
        const DesktopInstanceException('听泊初始化未完成，未处理转交的文件。'),
      );
    }
    try {
      await _removeOwnEndpoint();
    } on FileSystemException {
      // Still close and drain the actual inbox if storage became unwritable.
      // The OS lock remains authoritative until the owner releases its audio.
    }
    await _server.close(force: false);
    await _tail;
    await Future.wait(_active.toList());
    await _subscription.cancel();
  }

  /// Release only after [stopAcceptingAndDrain] and native player shutdown.
  Future<void> close() => _closing ??= _close();

  Future<void> _close() async {
    try {
      await stopAcceptingAndDrain();
    } finally {
      try {
        await _removeOwnEndpoint();
      } finally {
        try {
          await _lock.unlock();
        } finally {
          await _lock.close();
        }
      }
    }
  }

  Future<void> _removeOwnEndpoint() async {
    final endpoint = await _readEndpoint(directory);
    if (endpoint?.token == _token) {
      await File(p.join(directory.path, metadataName)).delete();
    }
  }

  static String _randomHex(int bytes) {
    final random = Random.secure();
    return List.generate(
      bytes,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
  }
}

final class DesktopInstanceException implements Exception {
  const DesktopInstanceException(this.message);
  final String message;

  @override
  String toString() => message;
}

final class _Endpoint {
  const _Endpoint(this.port, this.token, this.processId);
  final int port;
  final String token;
  final int processId;
}

final class _RequestResult {
  _RequestResult(this.paths) {
    future.ignore();
  }

  final List<String> paths;
  final _completer = Completer<void>();
  bool completed = false;
  Future<void> get future => _completer.future;

  void complete() {
    completed = true;
    _completer.complete();
  }

  void completeError(Object error, StackTrace stack) {
    completed = true;
    _completer.completeError(error, stack);
  }
}
