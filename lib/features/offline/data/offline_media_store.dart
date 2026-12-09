import 'dart:async';
import 'dart:io';

import '../domain/offline_media_store.dart';

export '../domain/offline_media_store.dart';

enum OfflineMediaFailure {
  unavailable,
  invalidContent,
  invalidOwnership,
  cancelled,
}

final class OfflineMediaStoreException implements Exception {
  const OfflineMediaStoreException(this.failure, [this.message = '离线媒体存储暂不可用']);
  final OfflineMediaFailure failure;
  final String message;
  @override
  String toString() => message;
}

final class OfflineMediaStoreHealth {
  const OfflineMediaStoreHealth({required this.available, this.message});
  final bool available;
  final String? message;
}

/// An external authoritative completed-audio store. Creation returns ownership,
/// not verification. Callers durably checkpoint that reference before copying.
abstract interface class OfflineMediaStore {
  OfflineMediaStoreDescriptor get descriptor;
  Future<OfflineMediaStoreHealth> health();
  Future<OfflineNativeDocument> createDocument({
    required String creationId,
    required String extension,
    required int expectedBytes,
    required String expectedSha1,
  });
  Future<void> copyVerifiedBody(
    File body,
    OfflineNativeDocument document, {
    required int expectedBytes,
    required String expectedSha1,
    void Function()? checkCurrent,
  });
  Future<OfflineMediaReference> verifyDocument(
    OfflineNativeDocument document, {
    required int expectedBytes,
    required String expectedSha1,
    void Function()? checkCurrent,
  });

  /// False means a positively observed missing/changed body. Temporary grant,
  /// provider, ownership and I/O failures throw and preserve the catalog entry.
  Future<bool> verifyReference(
    OfflineMediaReference reference, {
    void Function()? checkCurrent,
  });
  Future<void> exportVerifiedBody(
    OfflineMediaReference reference,
    File target, {
    void Function()? checkCurrent,
  });
  Future<void> removeDocument(OfflineNativeDocument document);
  Future<void> close();
}

/// The effective grant can change while the retained media descriptor remains
/// stable. Fresh observations bind both sides of an actual body read to it.
abstract interface class OfflineMediaStoreContentScope {
  Map<String, String> get contentVerificationScope;
}

/// Resolve retained references against their original store, independently of
/// the active destination for new publications. A returned store owns all of
/// its native calls; a failing factory must retain its own rollback resources.
final class OfflineMediaStoreRouter {
  OfflineMediaStoreRouter({
    OfflineMediaStoreDescriptor? initialDescriptor,
    required this.createStore,
  }) : _activeDescriptor = initialDescriptor {
    initialDescriptor?.toJson();
  }

  final Future<OfflineMediaStore> Function(OfflineMediaStoreDescriptor)
  createStore;
  OfflineMediaStoreDescriptor? _activeDescriptor;
  final _stores = <OfflineMediaStoreDescriptor, Future<OfflineMediaStore>>{};
  final _released = Set<OfflineMediaStore>.identity();
  final _mismatched = <OfflineMediaStore>[];
  Future<void>? _closing;
  bool _stopped = false;

  OfflineMediaStoreDescriptor? get activeDescriptor => _activeDescriptor;

  Future<OfflineMediaStore> resolve(OfflineMediaStoreDescriptor descriptor) {
    if (_stopped) return Future.error(StateError('离线媒体存储已关闭'));
    descriptor.toJson();
    if (descriptor.kind != OfflineMediaStoreKind.androidSaf) {
      return Future.error(
        ArgumentError('Private bodies use the manager directory'),
      );
    }
    final existing = _stores[descriptor];
    if (existing != null) return existing;
    final completion = Completer<OfflineMediaStore>();
    _stores[descriptor] = completion.future;
    unawaited(() async {
      try {
        final store = await createStore(descriptor);
        if (store.descriptor != descriptor) {
          _mismatched.add(store);
          try {
            await store.close();
            _released.add(store);
          } catch (_) {
            // Keep this returned owner for exact shutdown retry.
          }
          throw StateError('媒体目录与所选身份不匹配');
        }
        completion.complete(store);
      } catch (error, stack) {
        if (identical(_stores[descriptor], completion.future)) {
          _stores.remove(descriptor);
        }
        completion.completeError(error, stack);
      }
    }());
    return completion.future;
  }

  Future<void> activate(OfflineMediaStoreDescriptor? descriptor) async {
    if (_stopped) throw StateError('离线媒体存储已关闭');
    descriptor?.toJson();
    if (descriptor != null) await resolve(descriptor);
    if (_stopped) throw StateError('离线媒体存储已关闭');
    _activeDescriptor = descriptor;
  }

  Future<void> close() {
    final existing = _closing;
    if (existing != null) return existing;
    _stopped = true;
    final completion = Completer<void>();
    _closing = completion.future;
    final pending = _stores.values.toList();
    unawaited(() async {
      Object? failure;
      StackTrace? failureStack;
      final owned = <OfflineMediaStore>[];
      for (final future in pending) {
        OfflineMediaStore store;
        try {
          store = await future;
        } catch (_) {
          continue;
        }
        owned.add(store);
      }
      // A factory still pending at close admission may add its rollback owner
      // while we await its failed result above.
      owned.addAll(_mismatched);
      for (final store in owned) {
        if (_released.contains(store)) continue;
        try {
          await store.close();
          _released.add(store);
        } catch (error, stack) {
          failure ??= error;
          failureStack ??= stack;
        }
      }
      if (failure == null) {
        completion.complete();
      } else {
        _closing = null;
        completion.completeError(failure, failureStack!);
      }
    }());
    return completion.future;
  }
}
