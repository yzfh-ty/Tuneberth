import 'dart:async';
import 'dart:math';

import 'package:flutter/services.dart';

const _maximumInteger = 9007199254740991;
final _token = RegExp(r'^[a-f0-9]{32}$');
final _sha1 = RegExp(r'^[a-f0-9A-F]{40}$');

Map<Object?, Object?> _object(Object? value, Set<String> keys) {
  if (value is! Map ||
      value.length != keys.length ||
      !keys.containsAll(value.keys)) {
    throw const FormatException('Invalid SAF media storage response');
  }
  return value;
}

String _text(Map<Object?, Object?> value, String key, [int maximum = 16384]) {
  final text = value[key];
  if (text is! String ||
      text.isEmpty ||
      text.length > maximum ||
      text.contains('\u0000')) {
    throw const FormatException('Invalid SAF media storage response');
  }
  return text;
}

int _integer(Map<Object?, Object?> value, String key, {bool positive = false}) {
  final number = value[key];
  if (number is! int ||
      number < (positive ? 1 : 0) ||
      number > _maximumInteger) {
    throw const FormatException('Invalid SAF media storage response');
  }
  return number;
}

String _id(Map<Object?, Object?> value, String key) {
  final result = _text(value, key, 32);
  if (!_token.hasMatch(result)) {
    throw const FormatException('Invalid SAF storage identity');
  }
  return result;
}

Uri _uri(String value) {
  final uri = Uri.tryParse(value);
  if (uri == null ||
      uri.scheme != 'content' ||
      uri.authority.isEmpty ||
      uri.userInfo.isNotEmpty ||
      uri.hasQuery ||
      uri.hasFragment) {
    throw const FormatException('Invalid SAF storage URI');
  }
  return uri;
}

void _version(Map<Object?, Object?> value) {
  if (value['version'] is! int || value['version'] != 1) {
    throw const FormatException('Unsupported SAF storage reference');
  }
}

final class SafNativeStore {
  const SafNativeStore({
    required this.treeUri,
    required this.rootUri,
    required this.markerUri,
    required this.storeId,
    required this.grantPersistedAtMillis,
  });
  final Uri treeUri;
  final Uri rootUri;
  final Uri markerUri;
  final String storeId;
  final int grantPersistedAtMillis;

  factory SafNativeStore.fromJson(Object? raw) {
    final value = _object(raw, {
      'version',
      'treeUri',
      'rootUri',
      'markerUri',
      'storeId',
      'grantPersistedAtMillis',
    });
    _version(value);
    return SafNativeStore(
      treeUri: _uri(_text(value, 'treeUri')),
      rootUri: _uri(_text(value, 'rootUri')),
      markerUri: _uri(_text(value, 'markerUri')),
      storeId: _id(value, 'storeId'),
      grantPersistedAtMillis: _integer(value, 'grantPersistedAtMillis'),
    );
  }
  Map<String, Object> toJson() {
    final value = <String, Object>{
      'version': 1,
      'treeUri': treeUri.toString(),
      'rootUri': rootUri.toString(),
      'markerUri': markerUri.toString(),
      'storeId': storeId,
      'grantPersistedAtMillis': grantPersistedAtMillis,
    };
    SafNativeStore.fromJson(value);
    return value;
  }
}

final class SafNativeDocument {
  const SafNativeDocument({
    required this.documentUri,
    required this.documentId,
    required this.creationId,
    required this.storeId,
    required this.ownershipProof,
  });
  final Uri documentUri;
  final String documentId;
  final String creationId;
  final String storeId;
  final String ownershipProof;
  factory SafNativeDocument.fromJson(Object? raw) {
    final value = _object(raw, {
      'version',
      'documentUri',
      'documentId',
      'creationId',
      'storeId',
      'ownershipProof',
    });
    _version(value);
    return SafNativeDocument(
      documentUri: _uri(_text(value, 'documentUri')),
      documentId: _text(value, 'documentId', 8192),
      creationId: _id(value, 'creationId'),
      storeId: _id(value, 'storeId'),
      ownershipProof: _text(value, 'ownershipProof', 4096),
    );
  }
  Map<String, Object> toJson() {
    final value = <String, Object>{
      'version': 1,
      'documentUri': documentUri.toString(),
      'documentId': documentId,
      'creationId': creationId,
      'storeId': storeId,
      'ownershipProof': ownershipProof,
    };
    SafNativeDocument.fromJson(value);
    return value;
  }
}

final class SafWritableTree {
  const SafWritableTree({
    required this.treeUri,
    required this.name,
    required this.persistedAtMillis,
  });
  final Uri treeUri;
  final String name;
  final int persistedAtMillis;
  factory SafWritableTree.fromJson(Object? raw) {
    final value = _object(raw, {
      'treeUri',
      'name',
      'persistedAtMillis',
      'readable',
      'writable',
    });
    if (value['readable'] != true || value['writable'] != true) {
      throw const FormatException(
        'The provider did not confirm durable read/write access',
      );
    }
    return SafWritableTree(
      treeUri: _uri(_text(value, 'treeUri')),
      name: _text(value, 'name', 8192),
      persistedAtMillis: _integer(value, 'persistedAtMillis'),
    );
  }
}

final class SafNativeFingerprint {
  const SafNativeFingerprint({required this.sha1, required this.byteSize});
  final String sha1;
  final int byteSize;
  factory SafNativeFingerprint.fromJson(Object? raw) {
    final value = _object(raw, {'sha1', 'byteSize'});
    final digest = _text(value, 'sha1', 40);
    if (!_sha1.hasMatch(digest)) {
      throw const FormatException('Invalid SAF content fingerprint');
    }
    return SafNativeFingerprint(
      sha1: digest.toLowerCase(),
      byteSize: _integer(value, 'byteSize', positive: true),
    );
  }
}

final class AndroidSafMediaStoreException implements Exception {
  const AndroidSafMediaStoreException(this.code);
  final String code;
  @override
  String toString() => 'AndroidSafMediaStoreException($code)';
}

/// The native channel owns provider I/O. This facade owns its admitted replies
/// and cancellation acknowledgements, including queued/late provider opens.
final class AndroidSafMediaStoreBridge {
  AndroidSafMediaStoreBridge({MethodChannel? channel})
    : _channel = channel ?? const MethodChannel(channelName);
  static const channelName = 'de.tyverse.tuneberth/android_saf_media_store';
  final MethodChannel _channel;
  final _operations = <String, Future<Object?>>{};
  Future<void>? _closing;
  bool _accepting = true;

  static String newOperationId() {
    final random = Random.secure();
    return List.generate(
      16,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
  }

  Future<Object?> _invoke(String method, Map<String, Object?> arguments) async {
    try {
      return await _channel.invokeMethod<Object?>(method, arguments);
    } on PlatformException catch (error) {
      throw AndroidSafMediaStoreException(error.code);
    } on MissingPluginException {
      throw const AndroidSafMediaStoreException('UNSUPPORTED');
    }
  }

  Future<Object?> _operation(
    String method,
    String id,
    Map<String, Object?> arguments,
  ) {
    if (!_accepting || !_token.hasMatch(id) || _operations.containsKey(id)) {
      return Future.error(
        StateError('SAF storage operation is unavailable or duplicated'),
      );
    }
    final completion = Completer<Object?>();
    _operations[id] = completion.future;
    unawaited(() async {
      try {
        final response = await _invoke(method, {
          'operationId': id,
          ...arguments,
        });
        _operations.remove(id);
        completion.complete(response);
      } catch (error, stack) {
        // A failed reply may still own an unclosed provider resource. Keep its
        // identity until native cancellation explicitly acknowledges the drain.
        completion.completeError(error, stack);
      }
    }());
    return completion.future;
  }

  Future<SafWritableTree?> pickWritableTree({Uri? initialUri}) async {
    if (!_accepting) throw StateError('SAF media storage is closing');
    if (initialUri != null) _uri(initialUri.toString());
    final raw = await _operation('pickWritableTree', newOperationId(), {
      if (initialUri != null) 'initialUri': initialUri.toString(),
    });
    return raw == null ? null : SafWritableTree.fromJson(raw);
  }

  Future<SafNativeStore> prepareMediaStore({
    required String operationId,
    required Uri treeUri,
    required String storeId,
    required int grantPersistedAtMillis,
  }) async {
    _uri(treeUri.toString());
    _id({'storeId': storeId}, 'storeId');
    _integer({
      'grantPersistedAtMillis': grantPersistedAtMillis,
    }, 'grantPersistedAtMillis');
    final response = SafNativeStore.fromJson(
      await _operation('prepareMediaStore', operationId, {
        'treeUri': treeUri.toString(),
        'storeId': storeId,
        'grantPersistedAtMillis': grantPersistedAtMillis,
      }),
    );
    if (response.treeUri != treeUri ||
        response.storeId != storeId ||
        response.grantPersistedAtMillis != grantPersistedAtMillis) {
      throw const FormatException(
        'SAF provider returned a different storage identity',
      );
    }
    return response;
  }

  Future<SafNativeStore> recoverMediaStore({
    required String operationId,
    required SafNativeStore store,
  }) async {
    final response = SafNativeStore.fromJson(
      await _operation('recoverMediaStore', operationId, {
        'store': store.toJson(),
      }),
    );
    if (response.treeUri != store.treeUri ||
        response.rootUri != store.rootUri ||
        response.markerUri != store.markerUri ||
        response.storeId != store.storeId ||
        response.grantPersistedAtMillis != store.grantPersistedAtMillis) {
      throw const FormatException(
        'SAF provider returned a different storage identity',
      );
    }
    return response;
  }

  Future<SafNativeDocument> createMediaDocument({
    required String operationId,
    required SafNativeStore store,
    required String creationId,
    required String displayName,
    required String mimeType,
  }) async {
    _id({'creationId': creationId}, 'creationId');
    _text({'displayName': displayName}, 'displayName', 255);
    _text({'mimeType': mimeType}, 'mimeType', 128);
    final response = SafNativeDocument.fromJson(
      await _operation('createMediaDocument', operationId, {
        'store': store.toJson(),
        'creationId': creationId,
        'displayName': displayName,
        'mimeType': mimeType,
      }),
    );
    if (response.storeId != store.storeId ||
        response.creationId != creationId) {
      throw const FormatException(
        'SAF provider returned a different document identity',
      );
    }
    return response;
  }

  Future<SafNativeFingerprint> _contentOperation(
    String method,
    String operationId,
    SafNativeStore store,
    SafNativeDocument document,
    String sha1,
    int bytes,
    Map<String, Object?> path,
  ) async {
    if (!_sha1.hasMatch(sha1)) {
      throw const FormatException('Invalid SAF content fingerprint');
    }
    _integer({'byteSize': bytes}, 'byteSize', positive: true);
    if (document.storeId != store.storeId) {
      throw const FormatException('SAF document belongs to another store');
    }
    final response = SafNativeFingerprint.fromJson(
      await _operation(method, operationId, {
        'store': store.toJson(),
        'document': document.toJson(),
        'expectedSha1': sha1,
        'expectedBytes': bytes,
        ...path,
      }),
    );
    if (response.sha1 != sha1.toLowerCase() || response.byteSize != bytes) {
      throw const AndroidSafMediaStoreException('CONTENT_MISMATCH');
    }
    return response;
  }

  Future<SafNativeFingerprint> copyMediaDocument({
    required String operationId,
    required SafNativeStore store,
    required SafNativeDocument document,
    required String privateSourcePath,
    required String expectedSha1,
    required int expectedBytes,
  }) => _contentOperation(
    'copyMediaDocument',
    operationId,
    store,
    document,
    expectedSha1,
    expectedBytes,
    {'privateSourcePath': privateSourcePath},
  );

  Future<SafNativeFingerprint> verifyMediaDocument({
    required String operationId,
    required SafNativeStore store,
    required SafNativeDocument document,
    required String expectedSha1,
    required int expectedBytes,
  }) => _contentOperation(
    'verifyMediaDocument',
    operationId,
    store,
    document,
    expectedSha1,
    expectedBytes,
    {},
  );

  Future<SafNativeFingerprint> copyMediaDocumentToPrivate({
    required String operationId,
    required SafNativeStore store,
    required SafNativeDocument document,
    required String privateTargetPath,
    required String expectedSha1,
    required int expectedBytes,
  }) => _contentOperation(
    'copyMediaDocumentToPrivate',
    operationId,
    store,
    document,
    expectedSha1,
    expectedBytes,
    {'privateTargetPath': privateTargetPath},
  );

  Future<void> deleteMediaDocument({
    required String operationId,
    required SafNativeStore store,
    required SafNativeDocument document,
  }) async {
    await _operation('deleteMediaDocument', operationId, {
      'store': store.toJson(),
      'document': document.toJson(),
    });
  }

  Future<void> releaseMediaStore({
    required String operationId,
    required SafNativeStore store,
  }) async {
    await _operation('releaseMediaStore', operationId, {
      'store': store.toJson(),
    });
  }

  Future<void> cancelMediaOperation(String operationId) async {
    if (!_token.hasMatch(operationId)) {
      throw ArgumentError('Invalid SAF operation identity');
    }
    await _invoke('cancelMediaOperation', {'operationId': operationId});
    final reply = _operations[operationId];
    if (reply != null) {
      await reply.then<void>((_) {}, onError: (Object _) {});
      _operations.remove(operationId);
    }
  }

  Future<void> close() {
    final existing = _closing;
    if (existing != null) return existing;
    _accepting = false;
    final completion = Completer<void>();
    _closing = completion.future;
    unawaited(() async {
      try {
        final pending = Map<String, Future<Object?>>.from(_operations);
        await Future.wait(pending.keys.map(cancelMediaOperation));
        await Future.wait(
          pending.values.map(
            (future) => future.then<void>((_) {}, onError: (Object _) {}),
          ),
        );
        completion.complete();
      } catch (error, stack) {
        _closing = null;
        completion.completeError(error, stack);
      }
    }());
    return completion.future;
  }
}
