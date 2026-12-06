import 'dart:async';

import 'android_audio_open.dart';

/// Keeps the Android channel, handled-request ledger and receipt retries alive
/// while a player graph is retired and replaced. There is only one borrower at
/// a time; retiring a borrower never closes the underlying native connection.
final class AndroidAudioInboxHost {
  AndroidAudioInboxHost({required AndroidAudioOpenConnection connection})
    : _connection = connection {
    _subscription = connection.requests.listen(
      _receive,
      onError: (Object error, StackTrace stack) {
        if (_closed) return;
        _error = (error, stack);
        _flush();
      },
    );
  }

  static const _maximumRequests = 64;
  final AndroidAudioOpenConnection _connection;
  late final StreamSubscription<AndroidAudioOpenRequest> _subscription;
  final _queued = <String, AndroidAudioOpenRequest>{};
  final _pendingAcknowledgements = <String>{};
  final _handled = <String>{};
  AndroidAudioInboxLease? _active;
  (Object, StackTrace)? _error;
  Future<void>? _closing;
  bool _started = false;
  bool _closed = false;
  bool _subscriptionCancelled = false;
  bool _connectionDisposed = false;

  AndroidAudioInboxLease acquire() {
    if (_closed || _active != null) {
      throw StateError('Android audio inbox is closed or already leased');
    }
    return _active = AndroidAudioInboxLease._(this);
  }

  void _receive(AndroidAudioOpenRequest request) {
    if (_closed ||
        _handled.contains(request.id) ||
        _pendingAcknowledgements.contains(request.id) ||
        _queued.containsKey(request.id) ||
        (_active?._delivered.containsKey(request.id) ?? false)) {
      return;
    }
    if (_queued.length + (_active?._delivered.length ?? 0) >=
        _maximumRequests) {
      // The native journal has the same limit and still owns the unacknowledged
      // request. A broken snapshot must never be acknowledged to make room.
      _error = (
        const AndroidAudioOpenException(
          'INBOX_FULL',
          '音频收件箱已满，请等待当前请求处理后重新选择。',
        ),
        StackTrace.current,
      );
      _flush();
      return;
    }
    _queued[request.id] = request;
    _flush();
  }

  void _flush() {
    final lease = _active;
    if (_closed || lease == null || !lease._canDeliver) return;
    while (_queued.isNotEmpty && lease._canDeliver) {
      final request = _queued.values.first;
      _queued.remove(request.id);
      lease._delivered[request.id] = request;
      lease._requests.add(request);
    }
    final error = _error;
    if (error != null && lease._canDeliver) {
      _error = null;
      lease._requests.addError(error.$1, error.$2);
    }
  }

  Future<void> _retryReceipts() async {
    for (final id in _pendingAcknowledgements.toList()) {
      try {
        await _connection.acknowledge(id);
        _confirmReceipt(id);
      } on AndroidAudioOpenException {
        // One explicit refresh is one bounded recovery attempt. Other requests
        // remain available while receipt storage is temporarily unavailable.
      }
    }
  }

  Future<void> _initialize() async {
    await _retryReceipts();
    if (_started) {
      await _connection.refresh();
    } else {
      _started = true;
      await _connection.initialize();
    }
  }

  void _confirmReceipt(String id) {
    _pendingAcknowledgements.remove(id);
    _handled.add(id);
    while (_handled.length > 512) {
      _handled.remove(_handled.first);
    }
  }

  Future<void> close() {
    final existing = _closing;
    if (existing != null) return existing;
    _closed = true;
    final completion = Completer<void>();
    // Install the shared result before any delegate cancellation or disposal
    // can synchronously call close again.
    _closing = completion.future;
    unawaited(() async {
      try {
        await _close();
        completion.complete();
      } catch (error, stack) {
        // Closing admission is permanent. Only the same owner's unconfirmed
        // cleanup may be explicitly retried after a native failure.
        if (identical(_closing, completion.future)) _closing = null;
        completion.completeError(error, stack);
      }
    }());
    return completion.future;
  }

  Future<void> _close() async {
    await _active?.dispose();
    if (!_subscriptionCancelled) {
      await _subscription.cancel();
      _subscriptionCancelled = true;
    }
    if (!_connectionDisposed) {
      await _connection.dispose();
      _connectionDisposed = true;
    }
  }
}

/// A single player graph's view of the process inbox. Only the graph that
/// received a request may mark it handled; stale generations cannot ACK or pick.
final class AndroidAudioInboxLease implements AndroidAudioOpenConnection {
  AndroidAudioInboxLease._(this._host) {
    _requests = StreamController<AndroidAudioOpenRequest>(
      sync: true,
      onListen: () {
        _listening = true;
        _everListened = true;
        // A synchronous controller must not emit inside stream.listen itself.
        scheduleMicrotask(_host._flush);
      },
      onPause: () => _paused = true,
      onResume: () {
        _paused = false;
        _host._flush();
      },
      onCancel: () => _listening = false,
    );
  }

  final AndroidAudioInboxHost _host;
  late final StreamController<AndroidAudioOpenRequest> _requests;
  final _delivered = <String, AndroidAudioOpenRequest>{};
  final _operations = <Future<void>>{};
  Future<void>? _initializing;
  Future<void>? _disposing;
  bool _initialized = false;
  bool _everListened = false;
  bool _listening = false;
  bool _paused = false;
  bool _retiring = false;

  bool get _canDeliver =>
      !_retiring &&
      _initialized &&
      _listening &&
      !_paused &&
      identical(_host._active, this);

  @override
  Stream<AndroidAudioOpenRequest> get requests => _requests.stream;

  Future<T> _run<T>(Future<T> Function() work) {
    if (_retiring || _host._closed || !identical(_host._active, this)) {
      return Future.error(StateError('Android audio inbox lease is retired'));
    }
    // Register before the delegate may synchronously reenter dispose.
    final settled = Completer<void>();
    _operations.add(settled.future);
    return Future<T>.sync(work).whenComplete(() {
      _operations.remove(settled.future);
      settled.complete();
    });
  }

  @override
  Future<void> initialize() {
    if (_retiring) {
      return Future.error(StateError('Android audio inbox lease is retired'));
    }
    return _initializing ??= _run(() async {
      await _host._initialize();
      if (_retiring) return;
      _initialized = true;
      _host._flush();
    });
  }

  @override
  Future<void> refresh() => _run(() async {
    await _host._retryReceipts();
    await _host._connection.refresh();
    if (_retiring) return;
    _initialized = true;
    _host._flush();
  });

  @override
  Future<void> acknowledge(String requestId) {
    if (_retiring || !_delivered.containsKey(requestId)) {
      return Future.error(StateError('Audio request belongs to another lease'));
    }
    // Mark handled before entering the native ACK. A failed durable receipt is
    // not permission for the replacement graph to import/play the request again.
    _delivered.remove(requestId);
    _host._pendingAcknowledgements.add(requestId);
    return _run(() async {
      await _host._connection.acknowledge(requestId);
      _host._confirmReceipt(requestId);
    });
  }

  @override
  Future<bool> pickAudioFiles() => _run(_host._connection.pickAudioFiles);

  @override
  Future<void> dispose() {
    final existing = _disposing;
    if (existing != null) return existing;
    _retiring = true;
    final completion = Completer<void>();
    _disposing = completion.future;
    unawaited(() async {
      try {
        await _dispose();
        completion.complete();
      } catch (error, stack) {
        if (identical(_disposing, completion.future)) _disposing = null;
        completion.completeError(error, stack);
      }
    }());
    return completion.future;
  }

  Future<void> _dispose() async {
    while (_operations.isNotEmpty) {
      await Future.wait(_operations.toList());
    }
    // Normally the graph drains its controller before disposing this lease.
    // If it abandons an already delivered request, its outcome is uncertain:
    // retain it, but never automatically restart playback in the next graph.
    final retained = <String, AndroidAudioOpenRequest>{
      for (final request in _delivered.values)
        request.id: AndroidAudioOpenRequest(
          id: request.id,
          action: request.action,
          uris: request.uris,
          persistedUris: request.persistedUris,
          recovered: true,
        ),
      ..._host._queued,
    };
    _host._queued
      ..clear()
      ..addAll(retained);
    _delivered.clear();
    if (!_everListened) {
      final subscription = _requests.stream.listen(
        (_) {},
        onError: (Object _, StackTrace _) {},
      );
      await subscription.cancel();
    }
    await _requests.close();
    if (identical(_host._active, this)) _host._active = null;
  }
}
