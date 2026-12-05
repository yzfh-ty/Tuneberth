import 'dart:async';

/// UI connections share this boundary; credentials and network execution stay
/// with the account owner. A directive is accepted synchronously, then applied
/// before the next call on this connection, without blocking on long queries.
abstract interface class OwnerRpc {
  String get bootId;
  Stream<OwnerRpcEvent> get events;
  bool get isClosed;
  void directive(String operation, Map<String, Object?> payload);
  Future<Map<String, Object?>> call(
    String operation,
    Map<String, Object?> payload, {
    void Function(Map<String, Object?> progress)? onProgress,
    bool Function()? isCancelled,
  });
}

abstract interface class OwnerRpcReady {
  Future<void> ensureConnected();
}

final class OwnerRpcEvent {
  const OwnerRpcEvent(this.kind, this.payload);
  final String kind;
  final Map<String, Object?> payload;
}

/// Implemented by account, gateway and download adapters in the same runtime.
/// Handlers start in receive order; their network futures may finish in any
/// order. Their synchronous authority changes must precede the first await.
abstract interface class OwnerRpcHandler {
  bool accepts(String operation);
  Future<Map<String, Object?>> handle(
    String operation,
    Map<String, Object?> payload,
    OwnerCallContext context,
  );
}

final class OwnerCallContext {
  const OwnerCallContext({
    required this.connectionId,
    required this.requestId,
    required this.isCancelled,
    required this.progress,
  });
  final String connectionId;
  final int requestId;
  final bool Function() isCancelled;
  final void Function(Map<String, Object?>) progress;
}

final class OwnerUnavailableException implements Exception {
  const OwnerUnavailableException();
  @override
  String toString() => '后台账号连接暂不可用，请重试';
}

final class OwnerProtocolException implements Exception {
  const OwnerProtocolException();
  @override
  String toString() => '后台连接需要重新同步';
}
