import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';

import '../network/open115_exception.dart';
import 'owner_rpc.dart';
import 'owner_wire.dart';

final class OwnerHandshake {
  const OwnerHandshake({
    required this.bootId,
    required this.connectionId,
    required this.filesPath,
    required this.cachePath,
  });
  final String bootId;
  final String connectionId;
  final String filesPath;
  final String cachePath;
}

abstract interface class OwnerTransport {
  Future<OwnerHandshake> attach();
  Future<String> exchange(String frame);
  Stream<String> get events;
  Stream<void> get disconnects;
  Future<void> detach();
}

/// Native leases are routed by connection ID even when more than one UI
/// consumer exists in a Flutter engine. A detach only releases this lease.
final class MethodChannelOwnerTransport implements OwnerTransport {
  MethodChannelOwnerTransport() {
    _installHandler();
    _instances.add(this);
  }
  static const _channel = MethodChannel('tuneberth/owner');
  static final _instances = <MethodChannelOwnerTransport>{};
  static bool _installed = false;
  static void _installHandler() {
    if (_installed) return;
    _installed = true;
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'event' && call.arguments is String) {
        final raw = call.arguments as String;
        final frame = OwnerWire.decodeFrame(raw);
        for (final instance in _instances.toList()) {
          if (instance._handshake?.connectionId == frame['connectionId'] &&
              instance._handshake?.bootId == frame['bootId']) {
            instance._events.add(raw);
          }
        }
      } else if (call.method == 'closed' && call.arguments is String) {
        for (final instance in _instances.toList()) {
          if (instance._handshake?.bootId == call.arguments) {
            instance._handshake = null;
            instance._disconnects.add(null);
          }
        }
      }
    });
  }

  final _events = StreamController<String>.broadcast();
  final _disconnects = StreamController<void>.broadcast();
  OwnerHandshake? _handshake;
  Future<OwnerHandshake>? _attaching;
  Future<void>? _detaching;
  Future<void>? _closing;
  bool _closed = false;

  @override
  Stream<String> get events => _events.stream;
  @override
  Stream<void> get disconnects => _disconnects.stream;
  @override
  Future<OwnerHandshake> attach() {
    if (_closed) return Future.error(const OwnerUnavailableException());
    final detaching = _detaching;
    if (detaching != null) return detaching.then((_) => attach());
    if (_handshake case final value?) return Future.value(value);
    return _attaching ??= _attach().whenComplete(() => _attaching = null);
  }

  Future<OwnerHandshake> _attach() async {
    final raw = await _channel.invokeMethod<String>('attach');
    if (raw == null || raw.length > 16 * 1024) {
      throw const OwnerProtocolException();
    }
    final value = OwnerWire.object(jsonDecode(raw));
    if (value.length != 5 || value['v'] != 1) {
      throw const OwnerProtocolException();
    }
    return _handshake = OwnerHandshake(
      bootId: OwnerWire.text(value, 'bootId'),
      connectionId: OwnerWire.text(value, 'connectionId'),
      filesPath: OwnerWire.text(value, 'filesPath', max: 4096),
      cachePath: OwnerWire.text(value, 'cachePath', max: 4096),
    );
  }

  @override
  Future<String> exchange(String frame) async {
    final result = await _channel.invokeMethod<String>('exchange', frame);
    if (result == null) throw const OwnerProtocolException();
    return result;
  }

  @override
  Future<void> detach() =>
      _detaching ??= _detach(_attaching).whenComplete(() => _detaching = null);

  Future<void> _detach(Future<OwnerHandshake>? attaching) async {
    if (attaching != null) {
      try {
        await attaching;
      } catch (_) {}
    }
    final handshake = _handshake;
    if (handshake == null) return;
    try {
      await _channel.invokeMethod<void>('detach', handshake.connectionId);
    } finally {
      if (identical(_handshake, handshake)) _handshake = null;
    }
  }

  Future<void> close() => _closing ??= _close();

  Future<void> _close() async {
    _closed = true;
    try {
      await detach();
    } finally {
      _instances.remove(this);
      await _events.close();
      await _disconnects.close();
    }
  }
}

/// No mutating RPC is retried. A later explicit call may obtain a fresh lease,
/// whose boot identity invalidates all old replies and facade authority.
final class OwnerClient implements OwnerRpc, OwnerRpcReady {
  OwnerClient({required this._transport}) {
    _eventSubscription = _transport.events.listen(
      _event,
      onError: (Object _) => _disconnected(),
    );
    _disconnectSubscription = _transport.disconnects.listen(
      (_) => _disconnected(),
    );
  }
  final OwnerTransport _transport;
  final _events = StreamController<OwnerRpcEvent>.broadcast(sync: true);
  late final StreamSubscription<String> _eventSubscription;
  late final StreamSubscription<void> _disconnectSubscription;
  OwnerHandshake? _handshake;
  Future<OwnerHandshake>? _attaching;
  Future<void>? _closing;
  Future<void> _lostLease = Future.value();
  Future<void> _directives = Future.value();
  final _directiveFailures = <String>{};
  final _pending = <int, Future<Map<String, Object?>>>{};
  final _progress = <int, void Function(Map<String, Object?>)>{};
  int _nextId = 0;
  int _generation = 0;
  int _directiveCount = 0;
  int _directiveBytes = 0;
  int _starting = 0;
  bool _closed = false;
  @override
  String get bootId => _handshake?.bootId ?? '';
  @override
  Stream<OwnerRpcEvent> get events => _events.stream;
  @override
  bool get isClosed => _closed;

  Future<void> initialize() async {
    await _attach();
  }

  @override
  Future<void> ensureConnected() => initialize();
  Future<OwnerHandshake> _attach() {
    if (_closed) return Future.error(const OwnerUnavailableException());
    if (_handshake case final value?) return Future.value(value);
    return _attaching ??= _lostLease
        .then((_) => _transport.attach())
        .then((value) {
          if (_closed) throw const OwnerUnavailableException();
          _handshake = value;
          _events.add(OwnerRpcEvent('connected', {'bootId': value.bootId}));
          return value;
        })
        .whenComplete(() => _attaching = null);
  }

  @override
  void directive(String operation, Map<String, Object?> payload) {
    if (_closed) throw const OwnerUnavailableException();
    final encoded = OwnerWire.message({
      'operation': operation,
      'payload': payload,
    });
    if (operation == 'account.cancelAuthorizing') {
      unawaited(
        _request(encoded, priority: true).then<void>(
          (_) {},
          onError: (Object _) {
            if (!_closed) {
              _events.add(const OwnerRpcEvent('directiveFailed', {}));
            }
          },
        ),
      );
      return;
    }
    if (_directiveCount >= 20000 ||
        _directiveBytes + encoded.length > OwnerWire.maximumRetainedBytes) {
      throw const OwnerUnavailableException();
    }
    _directiveCount++;
    _directiveBytes += encoded.length;
    final key =
        '$operation:${payload['trackId'] ?? (payload['track'] is Map ? (payload['track'] as Map)['id'] : '') ?? ''}';
    final next = _directives.then((_) async {
      try {
        await _request(encoded);
        _directiveFailures.remove(key);
      } catch (_) {
        _directiveFailures.add(key);
        _events.add(const OwnerRpcEvent('directiveFailed', {}));
      } finally {
        _directiveCount--;
        _directiveBytes -= encoded.length;
      }
    });
    _directives = next;
  }

  @override
  Future<Map<String, Object?>> call(
    String operation,
    Map<String, Object?> payload, {
    void Function(Map<String, Object?> progress)? onProgress,
    bool Function()? isCancelled,
  }) async {
    if (_maintenanceOperations.contains(operation)) {
      return callMaintenance(
        operation,
        payload,
        onProgress: onProgress,
        isCancelled: isCancelled,
      );
    }
    final encoded = OwnerWire.message({
      'operation': operation,
      'payload': payload,
    });
    final revoke =
        operation == 'account.disconnect' ||
        operation == 'account.cancelAuthorizing';
    if (!revoke) await _directives;
    if (!revoke &&
        _directiveFailures.isNotEmpty &&
        operation != 'account.snapshot' &&
        operation != 'account.restore' &&
        operation != 'account.setAppId') {
      throw const OwnerUnavailableException();
    }
    return _request(
      encoded,
      onProgress: onProgress,
      isCancelled: isCancelled,
      priority: revoke,
    );
  }

  static const _maintenanceOperations = {
    'maintenance.status',
    'maintenance.refresh',
    'maintenance.acquire',
    'maintenance.release',
    'maintenance.retire',
    // Device storage controls cannot depend on account/gateway directives.
    // They retain ordinary request capacity, not logout's priority slots.
    'storage.snapshot',
    'storage.refresh',
    'storage.plan',
    'storage.cancel',
    'storage.apply',
    'storage.reauthorize',
  };

  /// Maintenance controls cannot wait behind a directive that maintenance must
  /// drain. They still use ordinary capacity; the two authority-revocation
  /// slots remain reserved for logout and cancelling authorization.
  Future<Map<String, Object?>> callMaintenance(
    String operation,
    Map<String, Object?> payload, {
    void Function(Map<String, Object?> progress)? onProgress,
    bool Function()? isCancelled,
  }) {
    if (!_maintenanceOperations.contains(operation)) {
      return Future.error(const OwnerProtocolException());
    }
    return _request(
      OwnerWire.message({'operation': operation, 'payload': payload}),
      onProgress: onProgress,
      isCancelled: isCancelled,
    );
  }

  Future<Map<String, Object?>> _request(
    List<int> encoded, {
    void Function(Map<String, Object?>)? onProgress,
    bool Function()? isCancelled,
    bool priority = false,
  }) async {
    if (_closed ||
        _pending.length + _starting >=
            OwnerWire.maximumRequests - (priority ? 0 : 2)) {
      throw const OwnerUnavailableException();
    }
    _starting++;
    final OwnerHandshake handshake;
    try {
      handshake = await _attach();
    } finally {
      _starting--;
    }
    final generation = _generation;
    final id = ++_nextId;
    if (id > OwnerWire.maximumInteger) throw const OwnerUnavailableException();
    Timer? cancellation;
    var cancelSent = false;
    if (onProgress != null) _progress[id] = onProgress;
    void check() {
      if (_closed ||
          generation != _generation ||
          !identical(handshake, _handshake)) {
        throw const OwnerUnavailableException();
      }
    }

    Future<Map<String, Object?>> run() async {
      try {
        if (isCancelled?.call() ?? false) {
          throw const Open115Exception(
            kind: Open115ErrorKind.cancelled,
            message: '操作已取消',
          );
        }
        if (isCancelled != null) {
          cancellation = Timer.periodic(const Duration(milliseconds: 30), (_) {
            if (cancelSent || !(isCancelled())) return;
            cancelSent = true;
            unawaited(
              _transport
                  .exchange(
                    OwnerWire.frame(
                      bootId: handshake.bootId,
                      connectionId: handshake.connectionId,
                      requestId: id,
                      kind: 'cancel',
                    ),
                  )
                  .catchError((Object _) => ''),
            );
          });
        }
        final count =
            (encoded.length + OwnerWire.chunkBytes - 1) ~/ OwnerWire.chunkBytes;
        Map<String, Object?>? response;
        for (var index = 0; index < count; index++) {
          check();
          final start = index * OwnerWire.chunkBytes;
          final raw = await _transport.exchange(
            OwnerWire.frame(
              bootId: handshake.bootId,
              connectionId: handshake.connectionId,
              requestId: id,
              kind: 'request',
              index: index,
              count: count,
              data: encoded.sublist(
                start,
                (start + OwnerWire.chunkBytes).clamp(0, encoded.length),
              ),
            ),
          );
          check();
          response = _checkResponse(raw, handshake, id);
          if (index < count - 1 &&
              (response['kind'] != 'ack' ||
                  response['index'] != index ||
                  response['count'] != count)) {
            throw const OwnerProtocolException();
          }
        }
        if (response?['kind'] != 'result' || response?['index'] != 0) {
          throw const OwnerProtocolException();
        }
        final chunks = OwnerWire.integer(response!, 'count', min: 1);
        final data = <int>[...OwnerWire.data(response)];
        for (var index = 1; index < chunks; index++) {
          final raw = await _transport.exchange(
            OwnerWire.frame(
              bootId: handshake.bootId,
              connectionId: handshake.connectionId,
              requestId: id,
              kind: 'read',
              index: index,
              count: chunks,
            ),
          );
          check();
          response = _checkResponse(raw, handshake, id);
          if (response['kind'] != 'result' ||
              response['index'] != index ||
              response['count'] != chunks) {
            throw const OwnerProtocolException();
          }
          data.addAll(OwnerWire.data(response));
          if (data.length > OwnerWire.maximumMessageBytes) {
            throw const OwnerProtocolException();
          }
        }
        final result = OwnerWire.object(OwnerWire.readMessage(data));
        if (result['ok'] == false) {
          if (result['error'] == 'cloud') {
            final kind = Open115ErrorKind.values
                .where((value) => value.name == result['kind'])
                .firstOrNull;
            if (kind == null) throw const OwnerProtocolException();
            throw Open115Exception(
              kind: kind,
              message: kind == Open115ErrorKind.cancelled
                  ? '操作已取消'
                  : '115 请求未能完成，请重试',
              code: result['code'] as int?,
              httpStatus: result['httpStatus'] as int?,
            );
          }
          throw const OwnerUnavailableException();
        }
        if (result['ok'] != true || result.length != 2) {
          throw const OwnerProtocolException();
        }
        if (isCancelled?.call() ?? false) {
          throw const Open115Exception(
            kind: Open115ErrorKind.cancelled,
            message: '操作已取消',
          );
        }
        return OwnerWire.object(result['value']);
      } on PlatformException {
        _disconnected(
          expectedHandshake: handshake,
          expectedGeneration: generation,
        );
        throw const OwnerUnavailableException();
      } on MissingPluginException {
        _disconnected(
          expectedHandshake: handshake,
          expectedGeneration: generation,
        );
        throw const OwnerUnavailableException();
      } on OwnerProtocolException {
        _disconnected(
          expectedHandshake: handshake,
          expectedGeneration: generation,
        );
        rethrow;
      } finally {
        cancellation?.cancel();
        _progress.remove(id);
        // Releasing a response is never a reason to replay the operation or
        // change an already confirmed mutation into a second command.
        try {
          await _transport.exchange(
            OwnerWire.frame(
              bootId: handshake.bootId,
              connectionId: handshake.connectionId,
              requestId: id,
              kind: 'release',
            ),
          );
        } catch (_) {}
      }
    }

    final future = run();
    _pending[id] = future;
    try {
      return await future;
    } finally {
      _pending.remove(id);
    }
  }

  Map<String, Object?> _checkResponse(
    String raw,
    OwnerHandshake handshake,
    int id,
  ) {
    final frame = OwnerWire.decodeFrame(raw);
    if (frame['bootId'] != handshake.bootId ||
        frame['connectionId'] != handshake.connectionId ||
        frame['requestId'] != id) {
      throw const OwnerProtocolException();
    }
    return frame;
  }

  void _event(String raw) {
    if (_closed || _handshake == null) return;
    try {
      final frame = _checkResponse(raw, _handshake!, 0);
      if (frame['kind'] != 'event' ||
          frame['index'] != 0 ||
          frame['count'] != 1) {
        throw const OwnerProtocolException();
      }
      final value = OwnerWire.object(
        OwnerWire.readMessage(OwnerWire.data(frame)),
      );
      if (value.length != 2) throw const OwnerProtocolException();
      final kind = OwnerWire.text(value, 'kind');
      final payload = OwnerWire.object(value['payload']);
      if (kind == 'progress') {
        final id = OwnerWire.integer(payload, 'requestId', min: 1);
        _progress[id]?.call(OwnerWire.object(payload['value']));
      } else {
        _events.add(OwnerRpcEvent(kind, payload));
      }
    } catch (_) {
      _disconnected();
    }
  }

  void _disconnected({
    OwnerHandshake? expectedHandshake,
    int? expectedGeneration,
  }) {
    if (_closed ||
        (expectedHandshake != null &&
            !identical(expectedHandshake, _handshake)) ||
        (expectedGeneration != null && expectedGeneration != _generation)) {
      return;
    }
    _handshake = null;
    _generation++;
    _lostLease = _lostLease
        .then((_) => _transport.detach())
        .catchError((Object _) {});
    _events.add(const OwnerRpcEvent('disconnected', {}));
  }

  Future<void> close() {
    final existing = _closing;
    if (existing != null) return existing;
    final completion = Completer<void>();
    _closing = completion.future;
    unawaited(
      _close().then<void>(
        (_) => completion.complete(),
        onError: (Object error, StackTrace stackTrace) =>
            completion.completeError(error, stackTrace),
      ),
    );
    return completion.future;
  }

  Future<void> _close() async {
    _closed = true;
    _generation++;
    _events.add(const OwnerRpcEvent('closed', {}));
    final handshake = _handshake;
    if (handshake != null) {
      for (final id in _pending.keys.toList()) {
        unawaited(
          _transport
              .exchange(
                OwnerWire.frame(
                  bootId: handshake.bootId,
                  connectionId: handshake.connectionId,
                  requestId: id,
                  kind: 'cancel',
                ),
              )
              .catchError((Object _) => ''),
        );
      }
    }
    try {
      await _directives;
      await Future.wait([
        for (final call in _pending.values.toList())
          call.then<void>((_) {}, onError: (Object _) {}),
      ]);
      // A failed exchange may already be detaching this exact native lease.
      // Join its acknowledgement before attempting the final release.
      await _lostLease;
      await _transport.detach();
    } finally {
      await _eventSubscription.cancel();
      await _disconnectSubscription.cancel();
      try {
        if (_transport is MethodChannelOwnerTransport) {
          await (_transport).close();
        }
      } finally {
        await _events.close();
      }
    }
  }
}
