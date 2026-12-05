import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import '../network/open115_exception.dart';
import 'owner_rpc.dart';

/// JSON is split before crossing the platform channel. Both peers validate
/// byte limits before decoding and bound retained requests/results per lease.
abstract final class OwnerWire {
  static const version = 1;
  static const maximumFrameBytes = 256 * 1024;
  static const maximumMessageBytes = 16 * 1024 * 1024;
  static const chunkBytes = 48 * 1024;
  static const maximumChunks =
      (maximumMessageBytes + chunkBytes - 1) ~/ chunkBytes;
  static const maximumRequests = 32;
  static const maximumRetainedBytes = 64 * 1024 * 1024;
  static const maximumInteger = 9007199254740991;

  static Map<String, Object?> object(Object? value) {
    if (value is! Map || value.keys.any((key) => key is! String)) {
      throw const OwnerProtocolException();
    }
    return Map<String, Object?>.from(value);
  }

  static String text(Map<String, Object?> map, String key, {int max = 128}) {
    final value = map[key];
    if (value is! String || value.isEmpty || value.length > max) {
      throw const OwnerProtocolException();
    }
    return value;
  }

  static int integer(
    Map<String, Object?> map,
    String key, {
    int min = 0,
    int max = maximumInteger,
  }) {
    final value = map[key];
    if (value is! int || value < min || value > max) {
      throw const OwnerProtocolException();
    }
    return value;
  }

  static Uint8List message(Object? value) {
    final bytes = Uint8List.fromList(utf8.encode(jsonEncode(value)));
    if (bytes.length > maximumMessageBytes) {
      throw const OwnerProtocolException();
    }
    return bytes;
  }

  static Object? readMessage(List<int> bytes) {
    if (bytes.length > maximumMessageBytes) {
      throw const OwnerProtocolException();
    }
    try {
      return jsonDecode(utf8.decode(bytes));
    } catch (_) {
      throw const OwnerProtocolException();
    }
  }

  static Map<String, Object?> decodeFrame(String frame) {
    if (frame.length > maximumFrameBytes ||
        utf8.encode(frame).length > maximumFrameBytes) {
      throw const OwnerProtocolException();
    }
    try {
      final map = object(jsonDecode(frame));
      if (map['v'] is! int ||
          map['v'] != version ||
          map.length != 8 ||
          !map.keys.toSet().containsAll(const {
            'v',
            'bootId',
            'connectionId',
            'requestId',
            'kind',
            'index',
            'count',
            'data',
          })) {
        throw const OwnerProtocolException();
      }
      text(map, 'bootId');
      text(map, 'connectionId');
      integer(map, 'requestId');
      text(map, 'kind', max: 16);
      final count = integer(map, 'count', min: 1, max: maximumChunks);
      integer(map, 'index', max: count - 1);
      final data = map['data'];
      if (data is! String || data.length > ((chunkBytes + 2) ~/ 3) * 4) {
        throw const OwnerProtocolException();
      }
      return map;
    } on OwnerProtocolException {
      rethrow;
    } catch (_) {
      throw const OwnerProtocolException();
    }
  }

  static String frame({
    required String bootId,
    required String connectionId,
    required int requestId,
    required String kind,
    int index = 0,
    int count = 1,
    List<int> data = const [],
  }) {
    if (data.length > chunkBytes) throw const OwnerProtocolException();
    final encoded = jsonEncode({
      'v': version,
      'bootId': bootId,
      'connectionId': connectionId,
      'requestId': requestId,
      'kind': kind,
      'index': index,
      'count': count,
      'data': base64Encode(data),
    });
    decodeFrame(encoded);
    return encoded;
  }

  static Uint8List data(Map<String, Object?> frame) {
    try {
      final bytes = base64Decode(frame['data']! as String);
      if (bytes.length > chunkBytes) throw const OwnerProtocolException();
      return bytes;
    } catch (_) {
      throw const OwnerProtocolException();
    }
  }
}

typedef OwnerDispatch = Future<Map<String, Object?>> Function(
  String operation,
  Map<String, Object?> payload,
  OwnerCallContext context,
);

/// One server per runtime. A repeated request ID shares the same execution;
/// release drops large result bytes but retains its identity until detach.
final class OwnerWireServer {
  OwnerWireServer({
    required this.bootId,
    required this.dispatch,
    required this.sendEvent,
  });
  final String bootId;
  final OwnerDispatch dispatch;
  final void Function(String connectionId, String frame) sendEvent;
  final _connections = <String, _WireConnection>{};
  final _draining = <String, _WireConnection>{};
  bool _closed = false;

  Iterable<String> get connectionIds => List<String>.of(_connections.keys);

  void emit(OwnerRpcEvent event, {String? connectionId}) {
    if (_closed) return;
    final bytes = OwnerWire.message({
      'kind': event.kind,
      'payload': event.payload,
    });
    if (bytes.length > OwnerWire.chunkBytes) {
      throw const OwnerProtocolException();
    }
    for (final id in connectionId == null ? connectionIds : [connectionId]) {
      if (!_connections.containsKey(id)) continue;
      sendEvent(
        id,
        OwnerWire.frame(
          bootId: bootId,
          connectionId: id,
          requestId: 0,
          kind: 'event',
          data: bytes,
        ),
      );
    }
  }

  Future<String> exchange(String connectionId, String raw) async {
    if (_closed || _draining.containsKey(connectionId)) {
      throw const OwnerUnavailableException();
    }
    final frame = OwnerWire.decodeFrame(raw);
    if (frame['bootId'] != bootId || frame['connectionId'] != connectionId) {
      throw const OwnerProtocolException();
    }
    final id = OwnerWire.integer(frame, 'requestId', min: 1);
    final connection = _connections.putIfAbsent(
      connectionId,
      _WireConnection.new,
    );
    final kind = frame['kind'];
    if (kind == 'cancel') {
      connection.requests[id]?.cancelled = true;
      return _response(connectionId, id, 'ack');
    }
    final existing = connection.requests[id];
    if (kind == 'release') {
      if (existing == null || existing.result == null) {
        throw const OwnerProtocolException();
      }
      existing.result = null;
      existing.released = true;
      return _response(connectionId, id, 'ack');
    }
    if (kind == 'read') {
      if (existing == null || existing.result == null || existing.released) {
        throw const OwnerProtocolException();
      }
      return _result(
        connectionId,
        id,
        existing,
        OwnerWire.integer(frame, 'index'),
      );
    }
    if (kind != 'request') throw const OwnerProtocolException();
    final index = OwnerWire.integer(frame, 'index');
    final count = OwnerWire.integer(frame, 'count', min: 1);
    final bytes = OwnerWire.data(frame);
    final record = existing ?? _newRecord(connection, id, count);
    if (record.count != count || record.released) {
      throw const OwnerProtocolException();
    }
    final digest = sha256.convert(bytes).toString();
    if (index < record.digests.length) {
      if (record.digests[index] != digest) throw const OwnerProtocolException();
    } else {
      if (index != record.digests.length ||
          record.completion != null ||
          record.bytes.length + bytes.length > OwnerWire.maximumMessageBytes ||
          _retainedBytes + bytes.length > OwnerWire.maximumRetainedBytes) {
        throw const OwnerProtocolException();
      }
      record.digests.add(digest);
      record.bytes.add(bytes);
    }
    if (index != count - 1) {
      return _response(connectionId, id, 'ack', index: index, count: count);
    }
    record.completion ??= _run(connectionId, id, connection, record);
    await record.completion;
    if (record.released || record.result == null) {
      throw const OwnerProtocolException();
    }
    return _result(connectionId, id, record, 0);
  }

  int get _retainedBytes => [..._connections.values, ..._draining.values].fold(
    0,
    (sum, value) =>
        sum +
        value.requests.values.fold(
          0,
          (sum, record) =>
              sum +
              record.bytes.length +
              record.inflightBytes +
              (record.result?.length ?? 0),
        ),
  );

  _WireRequest _newRecord(_WireConnection connection, int id, int count) {
    if (connection.requests.length >= 256) {
      final removable = connection.requests.entries
          .where((entry) => entry.value.released)
          .map((entry) => entry.key)
          .toList();
      for (final key in removable.take(connection.requests.length - 255)) {
        // IDs below the high-water mark can never become new operations.
        connection.requests.remove(key);
        if (key > connection.retiredIdFloor) connection.retiredIdFloor = key;
      }
    }
    if (id <= connection.retiredIdFloor ||
        connection.requests.length >= 256 ||
        connection.requests.values.where((record) => !record.released).length >=
            OwnerWire.maximumRequests) {
      throw const OwnerProtocolException();
    }
    return connection.requests[id] = _WireRequest(count);
  }

  Future<void> _run(
    String connectionId,
    int id,
    _WireConnection connection,
    _WireRequest record,
  ) async {
    Map<String, Object?> result;
    try {
      record.inflightBytes = record.bytes.length;
      final request = OwnerWire.object(
        OwnerWire.readMessage(record.bytes.takeBytes()),
      );
      if (request.length != 2 ||
          !request.containsKey('operation') ||
          !request.containsKey('payload')) {
        throw const OwnerProtocolException();
      }
      final value = await dispatch(
        OwnerWire.text(request, 'operation'),
        OwnerWire.object(request['payload']),
        OwnerCallContext(
          connectionId: connectionId,
          requestId: id,
          isCancelled: () => record.cancelled || connection.detached || _closed,
          progress: (payload) {
            if (!connection.detached && !record.cancelled) {
              emit(
                OwnerRpcEvent('progress', {'requestId': id, 'value': payload}),
                connectionId: connectionId,
              );
            }
          },
        ),
      );
      result = {'ok': true, 'value': value};
    } on Open115Exception catch (error) {
      result = {
        'ok': false,
        'error': 'cloud',
        'kind': error.kind.name,
        'code': error.code,
        'httpStatus': error.httpStatus,
      };
    } catch (_) {
      result = {'ok': false, 'error': 'unavailable'};
    }
    record.inflightBytes = 0;
    Uint8List encoded;
    try {
      encoded = OwnerWire.message(result);
    } catch (_) {
      encoded = OwnerWire.message({'ok': false, 'error': 'unavailable'});
    }
    if (_retainedBytes + encoded.length > OwnerWire.maximumRetainedBytes) {
      encoded = OwnerWire.message({'ok': false, 'error': 'unavailable'});
    }
    record.result = encoded;
  }

  String _result(String connectionId, int id, _WireRequest record, int index) {
    final bytes = record.result!;
    final count =
        (bytes.length + OwnerWire.chunkBytes - 1) ~/ OwnerWire.chunkBytes;
    if (index < 0 || index >= count) throw const OwnerProtocolException();
    final start = index * OwnerWire.chunkBytes;
    final end = (start + OwnerWire.chunkBytes).clamp(0, bytes.length);
    return _response(
      connectionId,
      id,
      'result',
      index: index,
      count: count,
      data: bytes.sublist(start, end),
    );
  }

  String _response(
    String connectionId,
    int id,
    String kind, {
    int index = 0,
    int count = 1,
    List<int> data = const [],
  }) => OwnerWire.frame(
    bootId: bootId,
    connectionId: connectionId,
    requestId: id,
    kind: kind,
    index: index,
    count: count,
    data: data,
  );

  Future<void> detach(String connectionId) async {
    final connection = _connections.remove(connectionId);
    if (connection == null) return;
    connection.detached = true;
    _draining[connectionId] = connection;
    // An accepted mutation runs to its real conclusion; detach only revokes
    // query cancellation/progress and prevents publication to this UI lease.
    try {
      await Future.wait([
        for (final request in connection.requests.values) ?request.completion,
      ]);
    } finally {
      _draining.remove(connectionId);
    }
  }

  Future<void> close() async {
    _closed = true;
    await Future.wait([for (final id in connectionIds) detach(id)]);
    await Future.wait([
      for (final connection in _draining.values)
        for (final request in connection.requests.values) ?request.completion,
    ]);
  }
}

final class _WireConnection {
  final requests = <int, _WireRequest>{};
  int retiredIdFloor = 0;
  bool detached = false;
}

final class _WireRequest {
  _WireRequest(this.count);
  final int count;
  final bytes = BytesBuilder(copy: false);
  final digests = <String>[];
  Future<void>? completion;
  Uint8List? result;
  int inflightBytes = 0;
  bool cancelled = false;
  bool released = false;
}
