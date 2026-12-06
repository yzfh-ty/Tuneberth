import 'dart:async';

import 'package:flutter/services.dart';

final class AndroidAudioOpenException implements Exception {
  const AndroidAudioOpenException(this.code, this.message);
  final String code;
  final String message;
  @override
  String toString() => 'AndroidAudioOpenException($code): $message';
}

final class AndroidAudioOpenRequest {
  const AndroidAudioOpenRequest({
    required this.id,
    required this.action,
    required this.uris,
    required this.persistedUris,
    this.recovered = false,
  });

  final String id;
  final String action;
  final List<Uri> uris;
  final Set<Uri> persistedUris;

  /// Loaded from the native journal after process restart. Handling these
  /// requests must not restart audio or replace the user's restored queue.
  final bool recovered;

  bool get hasTemporaryContentPermission => uris.any(
    (uri) => uri.scheme == 'content' && !persistedUris.contains(uri),
  );
}

/// A graph may borrow an inbox connection without owning the process channel.
/// Acknowledgement means handling has finished, even when its durable receipt
/// fails and must later be retried without replaying the audio.
abstract interface class AndroidAudioOpenConnection {
  Stream<AndroidAudioOpenRequest> get requests;
  Future<void> initialize();
  Future<void> refresh();
  Future<void> acknowledge(String requestId);
  Future<bool> pickAudioFiles();
  Future<void> dispose();
}

/// One app-wide consumer of Android's acknowledged intent inbox.
///
/// The single-subscription stream buffers cold-start requests even when
/// initialize precedes listen. A wake-up only pulls the native inbox; it never
/// delivers a second copy of an already-emitted request. Acknowledge after the
/// app has handled the request (including a visible metadata/playback failure).
class AndroidAudioOpen implements AndroidAudioOpenConnection {
  AndroidAudioOpen({MethodChannel channel = const MethodChannel(channelName)})
    // Keep the public injection parameter stable.
    // ignore: prefer_initializing_formals
    : _channel = channel {
    _requests = StreamController<AndroidAudioOpenRequest>(
      onListen: () => _everListened = true,
    );
    _channel.setMethodCallHandler(_onNativeCall);
  }

  static const channelName = 'de.tyverse.tuneberth/android_audio_open';
  static const _maxRequests = 64;
  static const _maxUris = 256;
  static const _maxUriLength = 16384;
  final MethodChannel _channel;
  late final StreamController<AndroidAudioOpenRequest> _requests;
  final _emitted = <String>{};
  final _acknowledged = <String>{};
  final _pendingAcknowledgements = <String>{};
  final _acknowledgements = <String, Future<void>>{};
  Future<void>? _initializing;
  Future<void>? _refreshing;
  Future<void>? _disposing;
  bool _everListened = false;
  bool _started = false;
  bool _refreshAgain = false;
  bool _disposed = false;

  @override
  Stream<AndroidAudioOpenRequest> get requests => _requests.stream;

  @override
  Future<void> initialize() {
    _ensureOpen();
    _started = true;
    return _initializing ??= refresh();
  }

  @override
  Future<void> refresh() {
    _ensureOpen();
    _started = true;
    final existing = _refreshing;
    if (existing != null) {
      _refreshAgain = true;
      return existing;
    }
    final completion = Completer<void>();
    _refreshing = completion.future;
    unawaited(() async {
      try {
        do {
          _refreshAgain = false;
          // Retry only the receipt for handled requests. A failed durable ACK
          // must never cause a second import or playback in this process.
          for (final id in _pendingAcknowledgements.toList()) {
            try {
              await acknowledge(id);
            } on AndroidAudioOpenException {
              // Continue pulling other requests while storage is unavailable.
            }
            if (_disposed) return;
          }
          final raw = await _invoke<Object?>('pendingRequests');
          if (_disposed) return;
          if (raw is! List || raw.length > _maxRequests) {
            throw _invalidResponse();
          }
          // Validate the complete native snapshot before emitting any of it.
          final snapshot = raw.map(_decodeRequest).toList(growable: false);
          if (snapshot.map((request) => request.id).toSet().length !=
                  snapshot.length ||
              snapshot.fold(
                    0,
                    (count, request) => count + request.uris.length,
                  ) >
                  _maxUris) {
            throw _invalidResponse();
          }
          for (final request in snapshot) {
            if (!_acknowledged.contains(request.id) &&
                _emitted.add(request.id)) {
              _requests.add(request);
            }
          }
        } while (_refreshAgain && !_disposed);
        completion.complete();
      } catch (error, stack) {
        completion.completeError(error, stack);
      } finally {
        _refreshing = null;
        if (!completion.isCompleted) completion.complete();
      }
    }());
    return completion.future;
  }

  @override
  Future<void> acknowledge(String requestId) {
    _ensureOpen();
    if (requestId.isEmpty || requestId.length > 128) {
      throw ArgumentError.value(requestId, 'requestId');
    }
    final existing = _acknowledgements[requestId];
    if (existing != null) return existing;
    _pendingAcknowledgements.add(requestId);
    final operation = _acknowledge(requestId).whenComplete(() {
      _acknowledgements.remove(requestId);
    });
    _acknowledgements[requestId] = operation;
    return operation;
  }

  Future<void> _acknowledge(String requestId) async {
    await _invoke<void>('acknowledgeRequest', {'id': requestId});
    if (_disposed) return;
    _pendingAcknowledgements.remove(requestId);
    _emitted.remove(requestId);
    _acknowledged.add(requestId);
    while (_acknowledged.length > 512) {
      _acknowledged.remove(_acknowledged.first);
    }
  }

  /// Uses ACTION_OPEN_DOCUMENT. The selected batch is delivered through the
  /// same requests stream, avoiding a second playback path for picker results.
  @override
  Future<bool> pickAudioFiles() async {
    _ensureOpen();
    final selected = await _invoke<Object?>('pickAudioFiles');
    if (selected is! bool) throw _invalidResponse();
    if (selected && !_disposed) await refresh();
    return selected;
  }

  Future<void> _onNativeCall(MethodCall call) async {
    if (!_disposed && call.method == 'inboxFailure') {
      final code = call.arguments;
      if (code != 'INBOX_FULL' && code != 'INBOX_WRITE_FAILED') {
        throw _invalidResponse();
      }
      // Native may notify while returning the first snapshot. Deliver its
      // notice after that snapshot so the UI can report it after queued work.
      await _refreshing?.catchError((Object _) {});
      if (!_disposed) {
        _requests.addError(
          AndroidAudioOpenException(
            code as String,
            code == 'INBOX_FULL'
                ? '音频收件箱已满，这次选择未接收；请等待当前请求处理后重新选择。'
                : '音频收件箱暂时无法保存这次选择，请检查应用存储空间后重新选择。',
          ),
        );
      }
      return;
    }
    if (_disposed || call.method != 'pendingChanged') return;
    _refreshAgain = true;
    if (!_started) return;
    try {
      await refresh();
    } catch (error, stack) {
      if (!_disposed) _requests.addError(error, stack);
    }
  }

  Future<T?> _invoke<T>(
    String method, [
    Map<String, Object?>? arguments,
  ]) async {
    try {
      return await _channel.invokeMethod<T>(method, arguments);
    } on PlatformException catch (error) {
      throw AndroidAudioOpenException(error.code, switch (error.code) {
        'PICKER_BUSY' => '音频文件选择器已打开，请先完成当前选择',
        'NO_ACTIVITY' || 'ACTIVITY_DETACHED' => '请返回听泊前台后重新选择音频文件',
        'ENGINE_DETACHED' => '音频打开服务已关闭，请重新打开应用',
        'INBOX_CORRUPT' => '音频收件箱无法读取，已有记录已保留，请重启应用后重试',
        'INBOX_READ_FAILED' ||
        'INBOX_WRITE_FAILED' ||
        'INBOX_UNAVAILABLE' => '音频收件箱暂时无法读写，请检查应用存储空间后重试',
        _ => '暂时无法接收音频文件，请重新选择或从文件管理器再次打开',
      });
    } on MissingPluginException {
      throw const AndroidAudioOpenException(
        'UNAVAILABLE',
        '当前平台未提供 Android 音频打开服务',
      );
    }
  }

  static AndroidAudioOpenRequest _decodeRequest(Object? raw) {
    if (raw is! Map) throw _invalidResponse();
    final id = raw['id'];
    final action = raw['action'];
    final values = raw['uris'];
    final persisted = raw['persistedUris'];
    final recovered = raw.containsKey('recovered') ? raw['recovered'] : false;
    if (id is! String ||
        id.isEmpty ||
        id.length > 128 ||
        recovered is! bool ||
        action is! String ||
        !const {
          'android.intent.action.VIEW',
          'android.intent.action.SEND',
          'android.intent.action.SEND_MULTIPLE',
          'OPEN_DOCUMENT',
        }.contains(action) ||
        values is! List ||
        values.isEmpty ||
        values.length > _maxUris ||
        persisted is! List ||
        persisted.length > _maxUris) {
      throw _invalidResponse();
    }
    final uris = <Uri>{for (final value in values) _localUri(value)};
    final persistedUris = <Uri>{
      for (final value in persisted) _localUri(value),
    };
    if (persistedUris.any(
      (uri) => uri.scheme != 'content' || !uris.contains(uri),
    )) {
      throw _invalidResponse();
    }
    return AndroidAudioOpenRequest(
      id: id,
      action: action,
      uris: List.unmodifiable(uris),
      persistedUris: Set.unmodifiable(persistedUris),
      recovered: recovered,
    );
  }

  static Uri _localUri(Object? value) {
    final uri = value is String && value.length <= _maxUriLength
        ? Uri.tryParse(value)
        : null;
    if (uri == null ||
        uri.hasFragment ||
        uri.userInfo.isNotEmpty ||
        uri.path.isEmpty ||
        (uri.scheme != 'content' && uri.scheme != 'file') ||
        (uri.scheme == 'content' && uri.authority.isEmpty) ||
        (uri.scheme == 'file' &&
            (!uri.path.startsWith('/') ||
                uri.hasQuery ||
                (uri.authority.isNotEmpty && uri.authority != 'localhost')))) {
      throw _invalidResponse();
    }
    return uri;
  }

  static AndroidAudioOpenException _invalidResponse() =>
      const AndroidAudioOpenException(
        'INVALID_RESPONSE',
        '系统返回的音频打开请求无效，请重新选择文件',
      );

  void _ensureOpen() {
    if (_disposed) throw StateError('AndroidAudioOpen is disposed');
  }

  @override
  Future<void> dispose() => _disposing ??= _dispose();

  Future<void> _dispose() async {
    _disposed = true;
    _channel.setMethodCallHandler(null);
    await _refreshing?.catchError((Object _) {});
    if (!_everListened) {
      // Closing an unlistened single-subscription controller otherwise waits
      // forever for a consumer; discard only during explicit app teardown.
      final subscription = _requests.stream.listen(
        (_) {},
        onError: (Object _, StackTrace _) {},
      );
      await subscription.cancel();
    }
    await _requests.close();
  }
}
