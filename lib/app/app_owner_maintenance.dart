import 'dart:async';

import 'package:flutter/services.dart';

import '../core/owner/owner_client.dart';
import '../core/owner/owner_maintenance.dart';
import '../core/owner/owner_rpc.dart';
import '../core/owner/owner_wire.dart';
import '../core/owner/owner_storage.dart';
import '../features/offline/domain/android_offline_storage.dart';
import '../features/offline/domain/offline_media_store.dart';

/// A process-owned maintenance connection, never an account or download graph.
/// An uncertain exchange keeps its exact native connection and acquire nonce.
/// Only explicit caller retries send another mutation; terminal native closure
/// cannot reconnect this handle to another owner or connection.
final class AppOwnerMaintenance {
  AppOwnerMaintenance({required OwnerTransport transport})
    : _transport = _PinnedMaintenanceTransport(transport: transport) {
    _rpc = OwnerClient(transport: _transport);
    _controls = OwnerMaintenanceClient(rpc: _rpc);
  }

  factory AppOwnerMaintenance.live() {
    final transport = MethodChannelOwnerTransport();
    return AppOwnerMaintenance._native(transport);
  }

  AppOwnerMaintenance._native(MethodChannelOwnerTransport transport)
    : _transport = _PinnedMaintenanceTransport(
        transport: transport,
        retryDetach: (handshake) =>
            const MethodChannel('tuneberth/owner')
                .invokeMethod<void>('detach', handshake.connectionId),
        closeTransport: transport.close,
      ) {
    _rpc = OwnerClient(transport: _transport);
    _controls = OwnerMaintenanceClient(rpc: _rpc);
  }

  final _PinnedMaintenanceTransport _transport;
  late final OwnerClient _rpc;
  late final OwnerMaintenanceClient _controls;
  OwnerStorageClient? _storage;
  final _accepted = <Future<void>>{};
  Future<void>? _connecting;
  Future<BackupRestoreMaintenanceLease>? _acquiring;
  Future<OwnerMaintenanceStatus>? _releasing;
  Future<OwnerMaintenanceStatus>? _retiring;
  BackupRestoreMaintenanceLease? _lastRetiredLease;
  OwnerMaintenanceStatus? _retiredStatus;
  bool _retirementStarted = false;
  Future<void>? _closing;
  String? _acquisitionNonce;
  BackupRestoreMaintenanceLease? _lease;
  BackupRestoreMaintenanceLease? _lastReleasedLease;
  bool _releaseNeedsConfirmation = false;
  bool _closedToOperations = false;
  bool _rpcClosed = false;
  bool _closed = false;

  String get bootId => _transport.handshake?.bootId ?? '';
  String get connectionId => _transport.handshake?.connectionId ?? '';
  String? get acquisitionNonce => _acquisitionNonce;

  /// The exact acquire or pending-release identity, not proof of an active
  /// database lease once release has been attempted.
  BackupRestoreMaintenanceLease? get currentLease => _lease;
  bool get releaseNeedsConfirmation => _releaseNeedsConfirmation;
  bool get isTerminal => _transport.isTerminal;

  void _checkOpen() {
    if (_closedToOperations || _transport.isTerminal) {
      throw const OwnerUnavailableException();
    }
  }

  Future<T> _run<T>(Future<T> Function() action) {
    try {
      _checkOpen();
    } catch (error, stack) {
      return Future<T>.error(error, stack);
    }
    final settled = Completer<void>();
    _accepted.add(settled.future);
    return Future<T>.sync(action).whenComplete(() {
      _accepted.remove(settled.future);
      settled.complete();
    });
  }

  Future<void> _ensureConnected() {
    if (_transport.isTerminal) {
      return Future.error(const OwnerUnavailableException());
    }
    final existing = _connecting;
    if (existing != null) return existing;
    final completion = Completer<void>();
    _connecting = completion.future;
    unawaited(() async {
      try {
        await _rpc.ensureConnected();
        if (_transport.isTerminal) throw const OwnerUnavailableException();
        completion.complete();
      } catch (error, stack) {
        completion.completeError(error, stack);
      } finally {
        if (identical(_connecting, completion.future)) _connecting = null;
      }
    }());
    return completion.future;
  }

  Future<void> ensureConnected() => _run(_ensureConnected);

  Future<OwnerMaintenanceStatus> status() => _run(() async {
    await _ensureConnected();
    return _controls.status();
  });

  Future<OwnerMaintenanceStatus> refresh() => _run(() async {
    await _ensureConnected();
    return _controls.refresh();
  });

  Future<AndroidOfflineStorageSnapshot> applyStorage({
    required AndroidOfflineStorageSnapshot expected,
    required String planId,
    required BackupRestoreMaintenanceLease lease,
  }) => _run(() async {
    await _ensureConnected();
    if (_lease != lease ||
        _retirementStarted ||
        _releaseNeedsConfirmation ||
        _releasing != null ||
        lease.bootId != bootId ||
        lease.connectionId != connectionId) {
      throw const OwnerProtocolException();
    }
    final storage = _storage ??= OwnerStorageClient(rpc: _rpc);
    final originalPlan = expected.pending;
    if (expected.bootId != bootId || originalPlan?.id != planId) {
      throw const OwnerProtocolException();
    }
    final current = await storage.snapshot(refresh: true);
    if (current.pending == null) {
      if (current.active == originalPlan!.target &&
          current.storageGeneration == originalPlan.targetGeneration &&
          !current.recoveryRequired) {
        return current;
      }
      throw const OwnerProtocolException();
    }
    if (current.pending!.id != planId ||
        current.pending!.target != originalPlan!.target ||
        current.pending!.targetGeneration != originalPlan.targetGeneration) {
      throw const OwnerProtocolException();
    }
    return storage.apply(expected: current, planId: planId, lease: lease);
  });

  Future<AndroidOfflineStorageSnapshot> reauthorizeStorage({
    required AndroidOfflineStorageSnapshot expected,
    required String planId,
    required BackupRestoreMaintenanceLease lease,
    required List<OfflineNativeStore> renewedStores,
  }) => _run(() async {
    await _ensureConnected();
    if (_lease != lease ||
        _retirementStarted ||
        _releaseNeedsConfirmation ||
        _releasing != null ||
        lease.bootId != bootId ||
        lease.connectionId != connectionId ||
        expected.bootId != bootId ||
        expected.pending?.id != planId) {
      throw const OwnerProtocolException();
    }
    final storage = _storage ??= OwnerStorageClient(rpc: _rpc);
    final current = await storage.snapshot(refresh: true);
    if (current.pending?.id != planId ||
        current.pending?.target != expected.pending!.target ||
        current.pending?.targetGeneration !=
            expected.pending!.targetGeneration) {
      throw const OwnerProtocolException();
    }
    return storage.reauthorize(
      expected: current,
      planId: planId,
      lease: lease,
      renewedStores: renewedStores,
    );
  });

  Future<BackupRestoreMaintenanceLease> acquire({required String nonce}) {
    try {
      _checkOpen();
      if (!RegExp(r'^[A-Za-z0-9_.:-]{1,128}$').hasMatch(nonce)) {
        throw const OwnerProtocolException();
      }
      if ((_acquisitionNonce != null && _acquisitionNonce != nonce) ||
          _retirementStarted ||
          _releasing != null ||
          _releaseNeedsConfirmation) {
        throw StateError('原恢复维护请求尚未确认释放');
      }
    } catch (error, stack) {
      return Future.error(error, stack);
    }
    final existing = _acquiring;
    if (existing != null) return existing;
    _acquisitionNonce = nonce;
    final completion = Completer<BackupRestoreMaintenanceLease>();
    _acquiring = completion.future;
    unawaited(
      _run(() async {
        await _ensureConnected();
        final lease = await _controls.acquire(nonce: nonce);
        if (lease.bootId != bootId ||
            lease.connectionId != connectionId ||
            (_lease != null && _lease != lease)) {
          throw const OwnerProtocolException();
        }
        _lease = lease;
        return lease;
      }).then<void>(
        (lease) {
          if (identical(_acquiring, completion.future)) _acquiring = null;
          completion.complete(lease);
        },
        onError: (Object error, StackTrace stack) {
          if (identical(_acquiring, completion.future)) _acquiring = null;
          completion.completeError(error, stack);
        },
      ),
    );
    return completion.future;
  }

  Future<OwnerMaintenanceStatus> release(BackupRestoreMaintenanceLease lease) {
    try {
      _checkOpen();
      lease.validate();
      if (_retirementStarted ||
          (_acquisitionNonce != null && _acquisitionNonce != lease.nonce) ||
          (_lease != null && _lease != lease) ||
          (_acquisitionNonce == null && _lastReleasedLease != lease) ||
          _acquiring != null) {
        throw const OwnerProtocolException();
      }
    } catch (error, stack) {
      return Future.error(error, stack);
    }
    final existing = _releasing;
    if (existing != null) return existing;
    // Releasing may retire the durable lease before returning a blocked status
    // or losing its reply. Retain this exact identity until an explicit release
    // confirms both fences open; a same-nonce acquire must not allocate anew.
    _acquisitionNonce = lease.nonce;
    _lease = lease;
    _releaseNeedsConfirmation = true;
    final completion = Completer<OwnerMaintenanceStatus>();
    _releasing = completion.future;
    unawaited(
      _run(() async {
        await _ensureConnected();
        if (lease.bootId != bootId || lease.connectionId != connectionId) {
          throw const OwnerProtocolException();
        }
        final status = await _controls.release(lease);
        if (!status.recoveryRequired && !status.persistentBlocked) {
          _lastReleasedLease = lease;
          _acquisitionNonce = null;
          _lease = null;
          _releaseNeedsConfirmation = false;
        }
        return status;
      }).then<void>(
        (status) {
          if (identical(_releasing, completion.future)) _releasing = null;
          completion.complete(status);
        },
        onError: (Object error, StackTrace stack) {
          if (identical(_releasing, completion.future)) _releasing = null;
          completion.completeError(error, stack);
        },
      ),
    );
    return completion.future;
  }

  /// Final shutdown retires this capability while keeping ordinary Owner work
  /// fenced. An unfinished device migration must remain recoverable on disk.
  Future<OwnerMaintenanceStatus> retire(BackupRestoreMaintenanceLease lease) {
    try {
      _checkOpen();
      lease.validate();
      if (lease == _lastRetiredLease && _retiredStatus != null) {
        return Future.value(_retiredStatus!);
      }
      if ((_acquisitionNonce != null && _acquisitionNonce != lease.nonce) ||
          (_lease != null && _lease != lease) ||
          (_acquisitionNonce == null && _lastReleasedLease != lease) ||
          _acquiring != null ||
          _releasing != null) {
        throw const OwnerProtocolException();
      }
    } catch (error, stack) {
      return Future.error(error, stack);
    }
    final existing = _retiring;
    if (existing != null) return existing;
    _retirementStarted = true;
    _lease = lease;
    _acquisitionNonce = lease.nonce;
    _releaseNeedsConfirmation = true;
    final completion = Completer<OwnerMaintenanceStatus>();
    _retiring = completion.future;
    unawaited(
      _run(() async {
        await _ensureConnected();
        if (lease.bootId != bootId || lease.connectionId != connectionId) {
          throw const OwnerProtocolException();
        }
        final status = await _controls.retire(lease);
        _lastRetiredLease = lease;
        _retiredStatus = status;
        _lease = null;
        _acquisitionNonce = null;
        _releaseNeedsConfirmation = false;
        return status;
      }).then<void>(
        (status) {
          _retiring = null;
          completion.complete(status);
        },
        onError: (Object error, StackTrace stack) {
          _retiring = null;
          completion.completeError(error, stack);
        },
      ),
    );
    return completion.future;
  }

  /// Final process shutdown stops new controls before graph drains begin.
  /// Accepted controls retain their exact connection until they settle.
  void stopAdmission() => _closedToOperations = true;

  Future<void> close() {
    final existing = _closing;
    if (existing != null) return existing;
    if (_closed) return Future.value();
    stopAdmission();
    final completion = Completer<void>();
    _closing = completion.future;
    unawaited(() async {
      try {
        while (_accepted.isNotEmpty) {
          await Future.wait(_accepted.toList());
        }
        if (!_rpcClosed) {
          await _storage?.close();
          await _rpc.close();
          _rpcClosed = true;
        }
        await _transport.close();
        _closed = true;
        completion.complete();
      } catch (error, stack) {
        if (identical(_closing, completion.future)) _closing = null;
        completion.completeError(error, stack);
      }
    }());
    return completion.future;
  }
}

/// OwnerClient normally retires a failed lease before reconnecting. Maintenance
/// instead keeps that lease: reconnecting to a fresh connection could abandon
/// an already committed acquire. Only final process close detaches natively.
final class _PinnedMaintenanceTransport implements OwnerTransport {
  _PinnedMaintenanceTransport({
    required OwnerTransport transport,
    this._retryDetach,
    this._closeTransport,
  }) : _transport = transport {
    _eventSubscription = transport.events.listen(
      (raw) {
        if (_closed) return;
        try {
          final frame = OwnerWire.decodeFrame(raw);
          if (frame['kind'] == 'event') {
            final message = OwnerWire.object(
              OwnerWire.readMessage(OwnerWire.data(frame)),
            );
            if (message['kind'] == 'closed') _markTerminal();
          }
        } catch (_) {
          // The real client validates framing and fences malformed replies.
        }
        _events.add(raw);
      },
      onError: (Object error, StackTrace stack) {
        _markTerminal();
        _events.addError(error, stack);
      },
      onDone: _markTerminal,
    );
    _disconnectSubscription = transport.disconnects.listen(
      (_) => _markTerminal(),
      onError: (Object _, StackTrace _) => _markTerminal(),
    );
  }

  final OwnerTransport _transport;
  final Future<void> Function(OwnerHandshake handshake)? _retryDetach;
  final Future<void> Function()? _closeTransport;
  final _events = StreamController<String>.broadcast(sync: true);
  final _disconnects = StreamController<void>.broadcast(sync: true);
  late final StreamSubscription<String> _eventSubscription;
  late final StreamSubscription<void> _disconnectSubscription;
  Future<OwnerHandshake>? _attaching;
  OwnerHandshake? handshake;
  Future<void>? _closing;
  bool _terminal = false;
  bool _closed = false;
  bool _detachAttempted = false;
  bool _detached = false;
  bool _transportClosed = false;
  bool _eventsCancelled = false;
  bool _disconnectsCancelled = false;
  bool _attachmentUnconfirmed = false;

  bool get isTerminal => _terminal;

  void _markTerminal() {
    if (_terminal || _closed) return;
    _terminal = true;
    _disconnects.add(null);
  }

  @override
  Stream<String> get events => _events.stream;
  @override
  Stream<void> get disconnects => _disconnects.stream;

  @override
  Future<OwnerHandshake> attach() {
    if (_terminal || _closed) {
      return Future.error(const OwnerUnavailableException());
    }
    if (handshake case final value?) return Future.value(value);
    final existing = _attaching;
    if (existing != null) return existing;
    final completion = Completer<OwnerHandshake>();
    _attaching = completion.future;
    unawaited(() async {
      try {
        final value = await _transport.attach();
        handshake = value;
        if (_terminal || _closed) throw const OwnerUnavailableException();
        completion.complete(value);
      } catch (error, stack) {
        // A failed attach might already have created native ownership. Never
        // start another attachment just because its acknowledgement was lost.
        if (handshake == null) _attachmentUnconfirmed = true;
        completion.completeError(error, stack);
      }
    }());
    return completion.future;
  }

  @override
  Future<String> exchange(String frame) {
    if (_terminal || _closed) {
      return Future.error(const OwnerUnavailableException());
    }
    return _transport.exchange(frame);
  }

  @override
  Future<void> detach() async {
    // Local client invalidation must not release a maintenance capability.
  }

  Future<void> close() {
    final existing = _closing;
    if (existing != null) return existing;
    final completion = Completer<void>();
    _closing = completion.future;
    _closed = true;
    unawaited(() async {
      try {
        if (_attachmentUnconfirmed) {
          // Without a returned connection ID, a no-op local detach cannot
          // prove which native reference was released. Preserve uncertainty.
          throw const OwnerUnavailableException();
        }
        if (!_detached) {
          final retry = _retryDetach;
          final acquired = handshake;
          final alreadyAttempted = _detachAttempted;
          _detachAttempted = true;
          if (alreadyAttempted && retry != null && acquired != null) {
            await retry(acquired);
          } else {
            await _transport.detach();
          }
          _detached = true;
        }
        if (!_transportClosed) {
          await _closeTransport?.call();
          _transportClosed = true;
        }
        if (!_eventsCancelled) {
          await _eventSubscription.cancel();
          _eventsCancelled = true;
        }
        if (!_disconnectsCancelled) {
          await _disconnectSubscription.cancel();
          _disconnectsCancelled = true;
        }
        await _events.close();
        await _disconnects.close();
        completion.complete();
      } catch (error, stack) {
        if (identical(_closing, completion.future)) _closing = null;
        completion.completeError(error, stack);
      }
    }());
    return completion.future;
  }
}
