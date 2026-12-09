import 'dart:async';
import 'dart:io';

import 'package:tuneberth_android_saf/tuneberth_android_saf.dart';

import 'offline_media_store.dart';

/// One adapter owns one native facade and drains its real provider calls before
/// releasing the manager's directory lease. Persistent grants remain claimed.
final class AndroidSafOfflineMediaStore
    implements OfflineMediaStore, OfflineMediaStoreContentScope {
  AndroidSafOfflineMediaStore({
    required this.descriptor,
    AndroidSafMediaStoreBridge? bridge,
    this._effectiveNativeStore,
  }) : _bridge = bridge ?? AndroidSafMediaStoreBridge() {
    descriptor.toJson();
    if (descriptor.kind != OfflineMediaStoreKind.androidSaf) {
      throw ArgumentError('An Android SAF descriptor is required');
    }
  }

  @override
  final OfflineMediaStoreDescriptor descriptor;
  final AndroidSafMediaStoreBridge _bridge;
  final OfflineNativeStore Function()? _effectiveNativeStore;
  final _pending = <Future<void>>{};
  Future<void>? _closing;
  bool _closed = false;

  @override
  Map<String, String> get contentVerificationScope {
    final current = _native;
    return {
      'treeUri': current.treeUri.toString(),
      'rootUri': current.rootUri.toString(),
      'markerUri': current.markerUri.toString(),
      'grantPersistedAtMillis': current.grantPersistedAtMillis.toString(),
    };
  }

  SafNativeStore get _native {
    final original = descriptor.nativeStore!;
    final effective = _effectiveNativeStore?.call() ?? original;
    // A durable Owner binding can refresh only this physical root's grant.
    // Journal/storage generation and acknowledged document identities remain
    // unchanged, including when a stopped migration resumes its original plan.
    if (effective.storeId != original.storeId ||
        effective.treeUri != original.treeUri ||
        effective.rootUri != original.rootUri ||
        effective.markerUri != original.markerUri) {
      throw const OfflineMediaStoreException(
        OfflineMediaFailure.invalidOwnership,
        '目录授权绑定与原媒体目录不匹配',
      );
    }
    try {
      return SafNativeStore.fromJson(effective.toJson());
    } on FormatException {
      throw const OfflineMediaStoreException(
        OfflineMediaFailure.invalidOwnership,
        '目录授权绑定记录无效',
      );
    }
  }

  SafNativeDocument _document(OfflineNativeDocument value) =>
      SafNativeDocument.fromJson(value.toJson());

  OfflineMediaStoreException _failure(AndroidSafMediaStoreException error) =>
      OfflineMediaStoreException(
        switch (error.code) {
          'CONTENT_MISMATCH' ||
          'DOCUMENT_MISSING' => OfflineMediaFailure.invalidContent,
          'DOCUMENT_NOT_OWNED' ||
          'INVALID_STORE' ||
          'STORE_CONTENT_INVALID' ||
          'STORE_CONFLICT' ||
          'CREATION_NOT_NEW' => OfflineMediaFailure.invalidOwnership,
          'STORE_CANCELLED' || 'CANCELLED' => OfflineMediaFailure.cancelled,
          _ => OfflineMediaFailure.unavailable,
        },
        error.code == 'CONTENT_MISMATCH'
            ? '离线文件校验失败，请重新下载'
            : '离线媒体目录暂不可用，请检查目录授权后重试',
      );

  Future<T> _run<T>(
    Future<T> Function(String) invoke, {
    void Function()? checkCurrent,
  }) async {
    if (_closed) {
      throw const OfflineMediaStoreException(OfflineMediaFailure.unavailable);
    }
    checkCurrent?.call();
    final id = AndroidSafMediaStoreBridge.newOperationId();
    final drained = Completer<void>();
    _pending.add(drained.future);
    Object? cancellation;
    StackTrace? cancellationStack;
    Future<void>? cancel;
    void check() {
      if (cancellation != null) return;
      try {
        checkCurrent?.call();
      } catch (error, stack) {
        cancellation = error;
        cancellationStack = stack;
        // Drain the cancellation ACK as well as the original accepted call.
        cancel = _bridge
            .cancelMediaOperation(id)
            .then<void>((_) {}, onError: (Object _) {});
      }
    }

    final timer = checkCurrent == null
        ? null
        : Timer.periodic(const Duration(milliseconds: 40), (_) => check());
    try {
      T? value;
      Object? failure;
      StackTrace? failureStack;
      try {
        value = await invoke(id);
      } catch (error, stack) {
        failure = error;
        failureStack = stack;
      }
      timer?.cancel();
      check();
      await cancel;
      if (cancellation != null) {
        Error.throwWithStackTrace(cancellation!, cancellationStack!);
      }
      if (failure is AndroidSafMediaStoreException) throw _failure(failure);
      if (failure is FormatException) {
        throw const OfflineMediaStoreException(
          OfflineMediaFailure.unavailable,
          '离线文件验证结果无效，请重新授权目录后重试',
        );
      }
      if (failure != null) Error.throwWithStackTrace(failure, failureStack!);
      return value as T;
    } finally {
      timer?.cancel();
      await cancel;
      _pending.remove(drained.future);
      drained.complete();
    }
  }

  @override
  Future<OfflineMediaStoreHealth> health() async {
    try {
      final requested = _native;
      final recovered = await _run(
        (id) => _bridge.recoverMediaStore(operationId: id, store: requested),
      );
      if (OfflineNativeStore.fromJson(recovered.toJson()) !=
          OfflineNativeStore.fromJson(requested.toJson())) {
        throw const OfflineMediaStoreException(
          OfflineMediaFailure.invalidOwnership,
        );
      }
      return const OfflineMediaStoreHealth(available: true);
    } on OfflineMediaStoreException catch (error) {
      return OfflineMediaStoreHealth(available: false, message: error.message);
    }
  }

  @override
  Future<OfflineNativeDocument> createDocument({
    required String creationId,
    required String extension,
    required int expectedBytes,
    required String expectedSha1,
  }) async {
    final native = await _run(
      (id) => _bridge.createMediaDocument(
        operationId: id,
        store: _native,
        creationId: creationId,
        displayName: '$creationId.$extension',
        mimeType: switch (extension) {
          'mp3' => 'audio/mpeg',
          'flac' => 'audio/flac',
          'm4a' || 'aac' => 'audio/mp4',
          'ogg' || 'opus' => 'audio/ogg',
          'wav' => 'audio/wav',
          _ => 'application/octet-stream',
        },
      ),
    );
    final document = OfflineNativeDocument.fromJson(native.toJson());
    OfflineMediaPublication(
      descriptor: descriptor,
      creationId: creationId,
      phase: OfflineMediaPublicationPhase.created,
      document: document,
    ).toJson();
    return document;
  }

  void _fingerprint(SafNativeFingerprint value, int bytes, String digest) {
    if (value.byteSize != bytes || value.sha1 != digest) {
      throw const OfflineMediaStoreException(
        OfflineMediaFailure.invalidContent,
        '离线文件校验失败，请重新下载',
      );
    }
  }

  @override
  Future<void> copyVerifiedBody(
    File body,
    OfflineNativeDocument document, {
    required int expectedBytes,
    required String expectedSha1,
    void Function()? checkCurrent,
  }) async {
    final result = await _run(
      (id) => _bridge.copyMediaDocument(
        operationId: id,
        store: _native,
        document: _document(document),
        privateSourcePath: body.path,
        expectedSha1: expectedSha1,
        expectedBytes: expectedBytes,
      ),
      checkCurrent: checkCurrent,
    );
    _fingerprint(result, expectedBytes, expectedSha1);
  }

  @override
  Future<OfflineMediaReference> verifyDocument(
    OfflineNativeDocument document, {
    required int expectedBytes,
    required String expectedSha1,
    void Function()? checkCurrent,
  }) async {
    final result = await _run(
      (id) => _bridge.verifyMediaDocument(
        operationId: id,
        store: _native,
        document: _document(document),
        expectedSha1: expectedSha1,
        expectedBytes: expectedBytes,
      ),
      checkCurrent: checkCurrent,
    );
    _fingerprint(result, expectedBytes, expectedSha1);
    return OfflineMediaReference(
      descriptor: descriptor,
      document: document,
      byteSize: expectedBytes,
      sha1: expectedSha1,
    );
  }

  @override
  Future<bool> verifyReference(
    OfflineMediaReference reference, {
    void Function()? checkCurrent,
  }) async {
    if (reference.descriptor != descriptor) {
      throw const OfflineMediaStoreException(
        OfflineMediaFailure.invalidOwnership,
      );
    }
    try {
      await verifyDocument(
        reference.document,
        expectedBytes: reference.byteSize,
        expectedSha1: reference.sha1,
        checkCurrent: checkCurrent,
      );
      return true;
    } on OfflineMediaStoreException catch (error) {
      if (error.failure == OfflineMediaFailure.invalidContent) return false;
      rethrow;
    }
  }

  @override
  Future<void> exportVerifiedBody(
    OfflineMediaReference reference,
    File target, {
    void Function()? checkCurrent,
  }) async {
    if (reference.descriptor != descriptor) {
      throw const OfflineMediaStoreException(
        OfflineMediaFailure.invalidOwnership,
      );
    }
    final result = await _run(
      (id) => _bridge.copyMediaDocumentToPrivate(
        operationId: id,
        store: _native,
        document: _document(reference.document),
        privateTargetPath: target.path,
        expectedSha1: reference.sha1,
        expectedBytes: reference.byteSize,
      ),
      checkCurrent: checkCurrent,
    );
    _fingerprint(result, reference.byteSize, reference.sha1);
  }

  @override
  Future<void> removeDocument(OfflineNativeDocument document) => _run(
    (id) => _bridge.deleteMediaDocument(
      operationId: id,
      store: _native,
      document: _document(document),
    ),
  );

  @override
  Future<void> close() {
    final existing = _closing;
    if (existing != null) return existing;
    _closed = true;
    final completion = Completer<void>();
    _closing = completion.future;
    unawaited(() async {
      try {
        await _bridge.close();
        await Future.wait(_pending.toList());
        completion.complete();
      } catch (error, stack) {
        _closing = null;
        completion.completeError(error, stack);
      }
    }());
    return completion.future;
  }
}
