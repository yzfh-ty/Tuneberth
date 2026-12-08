import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';

import '../../../core/network/bounded_range_reader.dart';
import '../domain/music_track.dart';
import '../domain/audio_file_name.dart';
import 'cloud_audio_metadata_reader.dart';
import 'cloud_metadata_snapshot.dart';
import 'local_path_identity.dart';

/// SAF errors never represent a successful empty scan. Keep the previous rows.
final class AndroidSafException implements Exception {
  const AndroidSafException(this.code, this.message, [this.details]);

  final String code;
  final String message;
  final Object? details;

  bool get isCancelled =>
      code == 'SCAN_CANCELLED' ||
      code == 'READ_CANCELLED' ||
      code == 'VERIFY_CANCELLED';
  bool get needsAuthorization =>
      code == 'GRANT_DENIED' || code == 'SOURCE_UNAVAILABLE';

  @override
  String toString() => 'AndroidSafException($code): $message';
}

final class AndroidSafTree {
  const AndroidSafTree({
    required this.uri,
    required this.name,
    required this.readable,
    this.persistedAtMillis = 0,
    this.errorCode = '',
    this.errorMessage = '',
  });

  final Uri uri;
  final String name;
  final bool readable;
  final int persistedAtMillis;
  final String errorCode;
  final String errorMessage;

  factory AndroidSafTree._fromMap(Map<Object?, Object?> map) => AndroidSafTree(
    uri: _contentUri(_requiredString(map, 'uri')),
    name: _string(map, 'name'),
    readable: map['readable'] == true,
    persistedAtMillis: _integer(map, 'persistedAtMillis'),
    errorCode: _string(map, 'errorCode'),
    errorMessage: _string(map, 'errorMessage'),
  );
}

/// mpv borrows [uri]'s descriptor. Release only after unloading/stopping its
/// media, including on load errors; releasing while mpv reads it is unsafe.
final class AndroidPlaybackLease {
  AndroidPlaybackLease._({
    required this.id,
    required this.uri,
    required this.seekable,
    required Future<void> Function() release,
    // Keep the callback constructor public while exposing an idempotent method.
    // ignore: prefer_initializing_formals
  }) : _release = release;

  final String id;
  final Uri uri;
  final bool seekable;
  final Future<void> Function() _release;
  Future<void>? _released;

  Future<void> release() => _released ??= _release();
}

/// One explicitly opened source, independent of a persisted folder scan.
final class AndroidSafOpenedDocument {
  const AndroidSafOpenedDocument({
    required this.uri,
    required this.track,
    required this.persistedRead,
    required this.seekable,
  });

  final Uri uri;
  final MusicTrack track;
  final bool persistedRead;
  final bool seekable;
  bool get needsReopen => uri.scheme == 'content' && !persistedRead;
}

/// A native fresh read, not a grant or a cached scanner fingerprint.
final class AndroidSafDocumentContent {
  AndroidSafDocumentContent({
    required this.sha1,
    required this.byteSize,
    required Map<String, String> sourceScope,
  }) : sourceScope = Map.unmodifiable(sourceScope);

  final String sha1;
  final int byteSize;
  final Map<String, String> sourceScope;
}

/// Android-only platform adapter. Inject one shared instance on Android; no
/// filesystem path normalization or File(contentUri) is involved.
class AndroidSafLibrary {
  AndroidSafLibrary({
    MethodChannel channel = const MethodChannel(channelName),
    this.cancellationPollInterval = const Duration(milliseconds: 100),
    CloudAudioMetadataReader? snapshotReader,
    // Public dependency injection names remain stable for callers and tests.
    // ignore: prefer_initializing_formals
  }) : _channel = channel,
       // ignore: prefer_initializing_formals
       _snapshotReader = snapshotReader {
    if (cancellationPollInterval <= Duration.zero) {
      throw ArgumentError.value(cancellationPollInterval);
    }
    _channel.setMethodCallHandler(_onNativeCall);
  }

  static const channelName = 'de.tyverse.tuneberth/android_saf_library';
  final MethodChannel _channel;
  final CloudAudioMetadataReader? _snapshotReader;
  final Duration cancellationPollInterval;
  final _scans = <String, _ActiveScan>{};
  final _leases = <String, AndroidPlaybackLease>{};
  final _verifications = <String, _ActiveVerification>{};
  int _sequence = 0;
  bool _disposed = false;
  Future<void>? _disposing;
  bool _metadataReaderDisposed = false;

  /// null means the user dismissed the picker. Success means both persisted
  /// read permission and an actual provider/root query were verified natively.
  Future<AndroidSafTree?> pickTree({Uri? initialUri}) async {
    final value = await _invoke<Object?>('pickTree', {
      if (initialUri != null) 'initialUri': initialUri.toString(),
    });
    return value == null ? null : AndroidSafTree._fromMap(_map(value));
  }

  /// Includes unavailable persisted roots so settings can offer reauthorization.
  Future<List<AndroidSafTree>> persistedTrees() async {
    final value = await _invoke<Object?>('persistedTrees');
    return _list(value)
        .map((item) => AndroidSafTree._fromMap(_map(item)))
        .toList(growable: false);
  }

  /// Does not close active playback leases. Unload media before revoking a root.
  Future<void> releaseGrant(Uri treeUri) async {
    await _invoke<void>('releaseGrant', {'treeUri': treeUri.toString()});
  }

  /// Document IDs are opaque and case sensitive; the ID remains stable when a
  /// document is reached through a different overlapping tree grant.
  static String stableIdForDocument(Uri documentUri, String documentId) =>
      'local:saf:${sha1.convert(utf8.encode('${documentUri.authority}\u0000$documentId'))}';

  /// The native side returns a complete tree or an error, never partial rows.
  /// Covers <=4 MiB alone enter internal cache; audio is streamed for SHA-1.
  /// MMR has no embedded-lyrics API; same-directory LRC is limited to 512 KiB.
  Future<List<MusicTrack>> scanTree(
    Uri treeUri, {
    Iterable<MusicTrack> existingTracks = const [],
    String? scanId,
    bool Function()? isCancelled,
    void Function(int scanned, int found)? onProgress,
  }) async {
    _ensureOpen();
    _contentUri(treeUri.toString());
    if (isCancelled?.call() ?? false) throw _cancelled();
    final id =
        scanId ?? '${DateTime.now().microsecondsSinceEpoch}-${_sequence++}';
    if (_scans.containsKey(id)) {
      throw const AndroidSafException('SCAN_BUSY', 'This scan ID is active');
    }
    final scan = _ActiveScan(id, isCancelled, onProgress);
    _scans[id] = scan;
    final timer = Timer.periodic(cancellationPollInterval, (_) => _poll(scan));
    try {
      final previous = [
        for (final track in existingTracks)
          if (track.isLocal &&
              track.filePath.startsWith('content://') &&
              track.fileModifiedMicros > 0 &&
              track.fileModifiedMicros % 1000 == 0 &&
              _digest.hasMatch(track.sha1))
            {
              'uri': track.filePath,
              'size': track.fileSize,
              'modifiedMillis': track.fileModifiedMicros ~/ 1000,
              'sha1': track.sha1,
            },
      ];
      final value = await _invoke<Object?>('scanTree', {
        'scanId': id,
        'treeUri': treeUri.toString(),
        'previous': previous,
      });
      _poll(scan);
      if (scan.callbackError != null) {
        Error.throwWithStackTrace(scan.callbackError!, scan.callbackStack!);
      }
      if (scan.cancelled || _disposed) throw _cancelled();
      final tracks = _list(value)
          .map((record) => _track(treeUri, _map(record)))
          .toList(growable: false);
      if (tracks.map((track) => track.id).toSet().length != tracks.length) {
        throw const AndroidSafException(
          'INVALID_RESPONSE',
          'The provider returned duplicate document identities',
        );
      }
      final parser = _snapshotReader;
      if (parser == null) return tracks;
      final enriched = <MusicTrack>[];
      for (final track in tracks) {
        _poll(scan);
        if (scan.cancelled || _disposed) throw _cancelled();
        var result = track;
        if (track.fileSize > 0 &&
            CloudMetadataSnapshot.supports(track.extension)) {
          try {
            final reader = _SafMetadataByteReader(this, scan, track);
            final snapshot = await CloudMetadataSnapshot.extract(
              reader,
              track.extension,
            );
            result = await parser.parseLocalSnapshot(
              track,
              snapshot,
              isCancelled: () => scan.cancelled || _disposed,
            );
          } on AndroidSafException catch (error) {
            if (error.code != 'NOT_SEEKABLE') rethrow;
          } on CloudMetadataReadException {
            // Unsupported/malformed bounded tags keep the native tag fallback.
          } catch (_) {
            // The shared parser is best effort; provider access errors above
            // still abort the entire scan rather than replacing a partial tree.
          }
        }
        _poll(scan);
        if (scan.cancelled || _disposed) throw _cancelled();
        enriched.add(result);
        onProgress?.call(tracks.length, enriched.length);
      }
      return enriched;
    } finally {
      timer.cancel();
      _scans.remove(id);
    }
  }

  Future<bool> cancelScan(String scanId) async {
    _scans[scanId]?.cancelled = true;
    return await _invoke<bool>('cancelScan', {'scanId': scanId}) ?? false;
  }

  /// Reads bounded tags for a shared/picked audio source without hashing the
  /// whole file or inventing a persistent tree grant. Playback later acquires
  /// its own managed lease; this metadata read never borrows the player's FD.
  Future<AndroidSafOpenedDocument> readDocument(Uri uri) async {
    _externalAudioUri(uri);
    try {
      final record = _map(
        await _invoke<Object?>('readDocument', {'documentUri': uri.toString()}),
      );
      _ensureOpen();
      if (_requiredString(record, 'uri') != uri.toString() ||
          record['persistedRead'] is! bool ||
          record['seekable'] is! bool) {
        throw const AndroidSafException('INVALID_RESPONSE', '无效的音频文档信息');
      }
      final name = _requiredString(record, 'name');
      final documentId = _string(record, 'documentId');
      final path = uri.scheme == 'content'
          ? uri.toString()
          : uri.replace(host: '').toFilePath(windows: false);
      final identity = uri.scheme == 'file'
          // Match LocalLibraryScanner.stableIdForPath without introducing the
          // scanner -> SAF -> scanner dependency cycle.
          ? 'local:${sha1.convert(utf8.encode(LocalPathIdentity.normalize(path, windows: false)))}'
          : documentId.isNotEmpty
          ? stableIdForDocument(uri, documentId)
          : 'local:saf:opaque:${sha1.convert(utf8.encode('${uri.authority}\u0000$uri'))}';
      final fallback = parseAudioFileName(name);
      final size = _integer(record, 'size');
      final modified = _integer(record, 'modifiedMillis');
      final duration = _integer(record, 'durationMillis');
      final dot = name.lastIndexOf('.');
      final namedExtension = dot < 0
          ? ''
          : name.substring(dot + 1).toLowerCase();
      final extensionHint = _string(record, 'extensionHint').toLowerCase();
      const supportedExtensions = {
        'mp3',
        'flac',
        'wav',
        'm4a',
        'aac',
        'ogg',
        'opus',
        'wma',
        'alac',
        'ape',
        'aiff',
        'aif',
        'wv',
        'dsf',
        'dff',
        'mp4a',
      };
      final extension = supportedExtensions.contains(namedExtension)
          ? namedExtension
          : supportedExtensions.contains(extensionHint)
          ? extensionHint
          : namedExtension;
      final title = _string(record, 'title').trim();
      final artist = _string(record, 'artist').trim();
      return AndroidSafOpenedDocument(
        uri: uri,
        persistedRead: record['persistedRead'] == true,
        seekable: record['seekable'] == true,
        track: MusicTrack(
          id: identity,
          sourceId: uri.toString(),
          sourceType: MusicSourceType.local,
          title: title.isEmpty ? fallback.title : title,
          artist: artist.isEmpty ? fallback.artist : artist,
          album: _string(record, 'album'),
          albumArtist: _string(record, 'albumArtist'),
          genre: _string(record, 'genre'),
          year: _integer(record, 'year'),
          trackNumber: _integer(record, 'trackNumber'),
          discNumber: _integer(record, 'discNumber'),
          duration: duration > 0 ? Duration(milliseconds: duration) : null,
          fileName: name,
          extension: extension,
          fileSize: size < 0 ? 0 : size,
          filePath: path,
          modifiedAt: modified > 0 ? modified ~/ 1000 : 0,
          fileModifiedMicros: modified > 0 && size >= 0 ? modified * 1000 : 0,
          bitrate: _integer(record, 'bitrate'),
          sampleRate: _integer(record, 'sampleRate'),
          metadataLoaded: record['metadataLoaded'] == true,
        ),
      );
    } on AndroidSafException catch (error) {
      throw AndroidSafException(error.code, switch (error.code) {
        'GRANT_DENIED' => '音频读取授权已失效，请从文件管理器再次打开或重新选择文件',
        'SOURCE_UNAVAILABLE' => '音频文件已移除或暂时不可用，请重新选择文件',
        'UNSUPPORTED_AUDIO' => '请选择支持的音频文件',
        'INVALID_RESPONSE' => '系统返回的音频文档信息无效，请重新选择文件',
        _ => '无法读取音频文件，请重新选择或从文件管理器再次打开',
      });
    }
  }

  Future<AndroidPlaybackLease> openPlayback(Uri documentUri) async {
    _contentUri(documentUri.toString());
    final map = _map(
      await _invoke<Object?>('openPlayback', {
        'documentUri': documentUri.toString(),
      }),
    );
    final id = _requiredString(map, 'leaseId');
    final uri = Uri.tryParse(_string(map, 'uri'));
    final descriptor = uri == null ? null : int.tryParse(uri.authority);
    if (uri == null ||
        uri.scheme != 'fd' ||
        descriptor == null ||
        descriptor < 0 ||
        uri.path.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment) {
      // Even malformed responses must not leave a known native lease open.
      await _releasePlayback(id);
      throw const AndroidSafException(
        'INVALID_RESPONSE',
        'The platform returned an invalid playback descriptor',
      );
    }
    if (_disposed) {
      await _releasePlayback(id);
      throw StateError('AndroidSafLibrary is disposed');
    }
    final lease = AndroidPlaybackLease._(
      id: id,
      uri: uri,
      seekable: map['seekable'] == true,
      release: () => _releasePlayback(id),
    );
    _leases[id] = lease;
    return lease;
  }

  /// Completely reopens and hashes one persistently granted document. This
  /// never reads scan `previous` data, cached SHA-1 or a metadata byte range.
  Future<AndroidSafDocumentContent> verifyDocumentContent(
    Uri documentUri, {
    required String expectedSha1,
    required int expectedByteSize,
    String? verificationId,
    bool Function()? isCancelled,
  }) async {
    _ensureOpen();
    _contentUri(documentUri.toString());
    if (documentUri.toString().length > 16384 ||
        documentUri.userInfo.isNotEmpty ||
        documentUri.hasQuery ||
        documentUri.hasFragment ||
        documentUri.path.isEmpty ||
        !_digest.hasMatch(expectedSha1) ||
        expectedByteSize <= 0 ||
        expectedByteSize > 9007199254740991) {
      throw const AndroidSafException(
        'INVALID_TARGET',
        'A complete persistent document target is required',
      );
    }
    if (isCancelled?.call() ?? false) throw _verificationCancelled();
    // A cancellation callback can synchronously dispose this shared adapter.
    // No native request has been admitted yet at this boundary.
    if (_disposed) throw _verificationCancelled();
    final id =
        verificationId ??
        'verify-${DateTime.now().microsecondsSinceEpoch}-${_sequence++}';
    if (id.isEmpty ||
        id.length > 256 ||
        _verifications.containsKey(id) ||
        _verifications.length >= 8) {
      throw const AndroidSafException(
        'VERIFY_BUSY',
        'The verification ID is invalid or active',
      );
    }
    final operation = _ActiveVerification(id, isCancelled);
    _verifications[id] = operation;
    final timer = Timer.periodic(
      cancellationPollInterval,
      (_) => _pollVerification(operation),
    );
    try {
      final Object? response;
      try {
        response = await _invoke<Object?>('verifyDocumentContent', {
          'documentUri': documentUri.toString(),
          'verificationId': id,
          'expectedSha1': expectedSha1.toLowerCase(),
          'expectedByteSize': expectedByteSize,
        });
        operation.nativeDrainConfirmed = true;
      } on AndroidSafException catch (error) {
        // These are the native reader's completed/pre-admission failures.
        // Transport/detach/close-uncertain errors are deliberately excluded.
        if (_drainedVerificationFailures.contains(error.code)) {
          operation.nativeDrainConfirmed = true;
        }
        rethrow;
      }
      final record = _map(response);
      _pollVerification(operation);
      if (operation.callbackError != null) {
        Error.throwWithStackTrace(
          operation.callbackError!,
          operation.callbackStack!,
        );
      }
      if (operation.cancelled || _disposed) throw _verificationCancelled();
      const fields = {
        'documentUri',
        'authority',
        'documentId',
        'grantUri',
        'grantPersistedTime',
        'byteSize',
        'modifiedMillis',
        'flags',
        'mime',
        'displayName',
      };
      final rawScope = record['sourceScope'];
      if (record.length != 3 ||
          record['sha1'] is! String ||
          !_digest.hasMatch(record['sha1'] as String) ||
          record['byteSize'] is! int ||
          rawScope is! Map ||
          rawScope.length != fields.length ||
          !rawScope.keys.every(fields.contains) ||
          rawScope.values.any(
            (value) =>
                value is! String ||
                value.isEmpty ||
                value.length > 65536 ||
                utf8.decode(utf8.encode(value)) != value,
          )) {
        throw const AndroidSafException(
          'INVALID_RESPONSE',
          'Invalid fresh document verification',
        );
      }
      final scope = Map<String, String>.from(rawScope);
      final grant = Uri.tryParse(scope['grantUri']!);
      final size = record['byteSize'] as int;
      if (scope['documentUri'] != documentUri.toString() ||
          scope['authority'] != documentUri.authority ||
          scope['documentId']!.length > 512 ||
          grant?.scheme != 'content' ||
          grant?.authority != documentUri.authority ||
          int.tryParse(scope['grantPersistedTime']!) == null ||
          int.parse(scope['grantPersistedTime']!) < 0 ||
          int.tryParse(scope['modifiedMillis']!) == null ||
          int.parse(scope['modifiedMillis']!) < 0 ||
          int.tryParse(scope['flags']!) == null ||
          int.parse(scope['flags']!) < 0 ||
          size <= 0 ||
          size > 9007199254740991 ||
          scope['byteSize'] != '$size') {
        throw const AndroidSafException(
          'INVALID_RESPONSE',
          'Invalid persistent document scope',
        );
      }
      return AndroidSafDocumentContent(
        sha1: (record['sha1'] as String).toLowerCase(),
        byteSize: size,
        sourceScope: scope,
      );
    } on AndroidSafException {
      if (operation.cancelled || _disposed) throw _verificationCancelled();
      rethrow;
    } finally {
      timer.cancel();
      try {
        final cancellation = operation.cancellation;
        if (cancellation != null) await cancellation;
      } finally {
        operation.invocationFinished = true;
        _completeVerificationIfConfirmed(operation);
      }
    }
  }

  /// A true ACK means the native worker exited and closed its real resources.
  /// A cancellation request or an engine-detach error is not such an ACK.
  Future<bool> cancelDocumentVerification(String verificationId) async {
    final operation = _verifications[verificationId];
    if (operation != null) {
      operation.cancelled = true;
      final acknowledged = await _requestVerificationCancellation(
        operation,
        retry: true,
      );
      _completeVerificationIfConfirmed(operation);
      await operation.settled.future;
      return acknowledged;
    }
    return _cancelVerificationNative(verificationId);
  }

  /// The result future may fail because its transport disappeared while a
  /// native reader still owns resources. This separate future completes only
  /// after that exact admitted operation has confirmed a native drain.
  Future<void> waitForDocumentVerification(String verificationId) =>
      _verifications[verificationId]?.settled.future ?? Future<void>.value();

  void _completeVerificationIfConfirmed(_ActiveVerification operation) {
    if (!operation.invocationFinished ||
        !operation.nativeDrainConfirmed ||
        operation.settled.isCompleted) {
      return;
    }
    if (identical(_verifications[operation.id], operation)) {
      _verifications.remove(operation.id);
    }
    operation.settled.complete();
  }

  Future<void> releasePlayback(String leaseId) async {
    final lease = _leases[leaseId];
    if (lease != null) {
      await lease.release();
    } else {
      await _releasePlayback(leaseId);
    }
  }

  /// Call only after the playback engine has unloaded its source. Pending scans
  /// are cancelled and all leases owned by this adapter are released.
  Future<void> dispose() {
    final existing = _disposing;
    if (existing != null) return existing;
    final completion = Completer<void>();
    _disposing = completion.future;
    unawaited(
      _dispose().then(
        completion.complete,
        onError: (Object error, StackTrace stack) {
          if (identical(_disposing, completion.future)) _disposing = null;
          completion.completeError(error, stack);
        },
      ),
    );
    return completion.future;
  }

  Future<void> _dispose() async {
    _disposed = true;
    final cancellation = <Future<Object?>>[];
    for (final verification in _verifications.values.toList()) {
      cancellation.add(cancelDocumentVerification(verification.id));
    }
    // Failed/uncertain verification drain must retain shared playback leases,
    // metadata ownership and the platform handler for an exact close retry.
    await Future.wait(cancellation);
    cancellation.clear();
    for (final scan in _scans.values) {
      scan.cancelled = true;
      cancellation.add(
        _channel.invokeMethod<bool>('cancelScan', {'scanId': scan.id}),
      );
    }
    try {
      await Future.wait(cancellation);
    } finally {
      try {
        await Future.wait(
          _leases.values.toList().map((lease) => lease.release()),
        );
      } finally {
        if (!_metadataReaderDisposed) {
          _snapshotReader?.dispose();
          _metadataReaderDisposed = true;
        }
        _channel.setMethodCallHandler(null);
      }
    }
  }

  Future<void> _releasePlayback(String id) async {
    _leases.remove(id);
    try {
      await _channel.invokeMethod<void>('releasePlayback', {'leaseId': id});
    } on PlatformException catch (error) {
      throw AndroidSafException(
        error.code,
        error.message ?? error.code,
        error.details,
      );
    }
  }

  Future<T?> _invoke<T>(
    String method, [
    Map<String, Object?>? arguments,
  ]) async {
    _ensureOpen();
    try {
      return await _channel.invokeMethod<T>(method, arguments);
    } on PlatformException catch (error) {
      throw AndroidSafException(
        error.code,
        error.message ?? error.code,
        error.details,
      );
    }
  }

  void _ensureOpen() {
    if (_disposed) throw StateError('AndroidSafLibrary is disposed');
  }

  void _poll(_ActiveScan scan) {
    if (!scan.cancelled) {
      try {
        scan.cancelled = _disposed || (scan.isCancelled?.call() ?? false);
      } catch (error, stack) {
        scan.callbackError = error;
        scan.callbackStack = stack;
        scan.cancelled = true;
      }
    }
    if (scan.cancelled && !scan.sentCancellation) {
      scan.sentCancellation = true;
      // The awaited scan result carries native errors; timer futures must not
      // leak uncaught errors when an engine is detached during cancellation.
      unawaited(
        _channel
            .invokeMethod<bool>('cancelScan', {'scanId': scan.id})
            .then<void>((_) {}, onError: (Object _, StackTrace _) {}),
      );
    }
  }

  Future<bool> _cancelVerificationNative(String id) async {
    try {
      final response = await _channel.invokeMethod<Object?>(
        'cancelDocumentVerification',
        {'verificationId': id},
      );
      if (response is! bool) {
        throw const AndroidSafException(
          'INVALID_RESPONSE',
          'Missing native verification cancellation acknowledgement',
        );
      }
      return response;
    } on PlatformException catch (error) {
      throw AndroidSafException(
        error.code,
        error.message ?? error.code,
        error.details,
      );
    }
  }

  Future<bool> _requestVerificationCancellation(
    _ActiveVerification operation, {
    bool retry = false,
  }) {
    if (retry && operation.cancellationFailed) {
      operation.cancellation = null;
      operation.cancellationFailed = false;
    }
    final cancellation = operation.cancellation ??=
        _cancelVerificationNative(operation.id).then(
          (value) {
            if (value) {
              operation.nativeDrainConfirmed = true;
            } else if (!operation.nativeDrainConfirmed) {
              operation.cancellationFailed = true;
              throw const AndroidSafException(
                'VERIFY_DRAIN_UNCONFIRMED',
                'The exact native document reader drain is unconfirmed',
              );
            }
            return value;
          },
          onError: (Object error, StackTrace stack) {
            operation.cancellationFailed = true;
            Error.throwWithStackTrace(error, stack);
          },
        );
    cancellation.ignore();
    return cancellation;
  }

  void _pollVerification(_ActiveVerification operation) {
    if (!operation.cancelled) {
      try {
        operation.cancelled =
            _disposed || (operation.isCancelled?.call() ?? false);
      } catch (error, stack) {
        operation.callbackError = error;
        operation.callbackStack = stack;
        operation.cancelled = true;
      }
    }
    if (operation.cancelled) _requestVerificationCancellation(operation);
  }

  Future<void> _onNativeCall(MethodCall call) async {
    if (call.method != 'scanProgress' || _disposed) return;
    final args = _map(call.arguments);
    final scan = _scans[_string(args, 'scanId')];
    if (scan == null) return;
    _poll(scan);
    if (!scan.cancelled) {
      try {
        scan.onProgress?.call(
          _integer(args, 'scanned'),
          _integer(args, 'found'),
        );
      } catch (error, stack) {
        scan.callbackError = error;
        scan.callbackStack = stack;
        scan.cancelled = true;
        _poll(scan);
      }
    }
  }

  static final _digest = RegExp(r'^[0-9a-fA-F]{40}$');
  static const _drainedVerificationFailures = {
    'INVALID_ARGUMENT',
    'INVALID_TARGET',
    'INVALID_DOCUMENT',
    'VERIFY_BUSY',
    'PERSISTED_GRANT_REQUIRED',
    'UNSUPPORTED_DOCUMENT',
    'ANCESTRY_UNPROVEN',
    'CONTENT_MISMATCH',
    'SOURCE_CHANGED',
    'GRANT_DENIED',
    'SOURCE_UNAVAILABLE',
    'PROVIDER_LOADING',
    'READ_FAILED',
    'VERIFY_CANCELLED',
    'SCAN_CANCELLED',
  };

  static MusicTrack _track(Uri treeUri, Map<Object?, Object?> record) {
    final path = _requiredString(record, 'uri');
    final uri = _contentUri(path);
    final documentId = _requiredString(record, 'documentId');
    final name = _requiredString(record, 'name');
    final digest = _requiredString(record, 'sha1');
    if (!_digest.hasMatch(digest)) {
      throw const AndroidSafException(
        'INVALID_RESPONSE',
        'Missing/invalid SHA-1',
      );
    }
    final fallback = parseAudioFileName(name);
    final title = _string(record, 'title').trim();
    final artist = _string(record, 'artist').trim();
    final coverPath = _string(record, 'coverPath');
    final modifiedMillis = _integer(record, 'modifiedMillis');
    final durationMillis = _integer(record, 'durationMillis');
    final size = _integer(record, 'size');
    final dot = name.lastIndexOf('.');
    return MusicTrack(
      id: stableIdForDocument(uri, documentId),
      sourceId: treeUri.toString(),
      sourceType: MusicSourceType.local,
      title: title.isEmpty ? fallback.title : title,
      artist: artist.isEmpty ? fallback.artist : artist,
      album: _string(record, 'album'),
      albumArtist: _string(record, 'albumArtist'),
      genre: _string(record, 'genre'),
      year: _integer(record, 'year'),
      trackNumber: _integer(record, 'trackNumber'),
      discNumber: _integer(record, 'discNumber'),
      duration: durationMillis > 0
          ? Duration(milliseconds: durationMillis)
          : null,
      artwork: coverPath.isNotEmpty ? Uri.file(coverPath) : null,
      fileName: name,
      extension: dot >= 0 ? name.substring(dot + 1).toLowerCase() : '',
      fileSize: size < 0 ? 0 : size,
      sha1: digest.toLowerCase(),
      parentId: _string(record, 'parentUri'),
      filePath: path,
      modifiedAt: modifiedMillis > 0 ? modifiedMillis ~/ 1000 : 0,
      // A provider's unknown size must not turn into a reusable zero-byte
      // fingerprint when MusicTrack's display size falls back to zero.
      fileModifiedMicros: modifiedMillis > 0 && size >= 0
          ? modifiedMillis * 1000
          : 0,
      bitrate: _integer(record, 'bitrate'),
      sampleRate: _integer(record, 'sampleRate'),
      lyrics: _string(record, 'lyrics'),
      coverPath: coverPath,
      metadataLoaded: record['metadataLoaded'] == true,
    );
  }
}

final class _SafMetadataByteReader implements MetadataByteReader {
  _SafMetadataByteReader(this.library, this.scan, this.track);
  final AndroidSafLibrary library;
  final _ActiveScan scan;
  final MusicTrack track;
  final _segments = <({int start, Uint8List bytes})>[];
  int _bytes = 0;
  int _requests = 0;
  final _deadline = DateTime.now().add(const Duration(seconds: 12));
  @override
  int get totalSize => track.fileSize;

  @override
  Future<Uint8List> read(int start, int length) async {
    library._poll(scan);
    if (scan.cancelled || library._disposed) throw _cancelled();
    if (start < 0 ||
        start >= totalSize ||
        length <= 0 ||
        DateTime.now().isAfter(_deadline)) {
      throw const CloudMetadataReadException(
        'invalid or expired local metadata range',
      );
    }
    final wanted = math.min(length, totalSize - start);
    for (final segment in _segments) {
      if (start >= segment.start &&
          start + wanted <= segment.start + segment.bytes.length) {
        return Uint8List.sublistView(
          segment.bytes,
          start - segment.start,
          start - segment.start + wanted,
        );
      }
    }
    if (++_requests > 48 ||
        _bytes + wanted > CloudMetadataSnapshot.maxSnapshotBytes) {
      throw const CloudMetadataReadException('local metadata budget exceeded');
    }
    final rangeId = '${scan.id}-range-${library._sequence++}';
    try {
      final data = await library
          ._invoke<Uint8List>('readDocumentRange', {
            'documentUri': track.filePath,
            'offset': start,
            'length': wanted,
            'rangeId': rangeId,
            'scanId': scan.id,
            'expectedSize': track.fileSize,
            'expectedModifiedMillis': track.fileModifiedMicros ~/ 1000,
          })
          .timeout(const Duration(seconds: 12));
      if (data == null || data.length > wanted) {
        throw const CloudMetadataReadException(
          'invalid local metadata response',
        );
      }
      _bytes += data.length;
      _segments.add((start: start, bytes: data));
      return data;
    } on TimeoutException {
      throw const CloudMetadataReadException(
        'local metadata request timed out',
      );
    } finally {
      // Also cancels a provider still blocked after a Dart timeout.
      try {
        await library._channel.invokeMethod<bool>('cancelReadDocumentRange', {
          'rangeId': rangeId,
        });
      } catch (_) {}
    }
  }
}

final class _ActiveScan {
  _ActiveScan(this.id, this.isCancelled, this.onProgress);

  final String id;
  final bool Function()? isCancelled;
  final void Function(int, int)? onProgress;
  bool cancelled = false;
  bool sentCancellation = false;
  Object? callbackError;
  StackTrace? callbackStack;
}

final class _ActiveVerification {
  _ActiveVerification(this.id, this.isCancelled);
  final String id;
  final bool Function()? isCancelled;
  final settled = Completer<void>();
  bool cancelled = false;
  Future<bool>? cancellation;
  bool cancellationFailed = false;
  bool invocationFinished = false;
  bool nativeDrainConfirmed = false;
  Object? callbackError;
  StackTrace? callbackStack;
}

AndroidSafException _verificationCancelled() => const AndroidSafException(
  'VERIFY_CANCELLED',
  'Document verification was cancelled',
);

AndroidSafException _cancelled() =>
    const AndroidSafException('SCAN_CANCELLED', '本地扫描已取消，原有音乐库已保留');

Map<Object?, Object?> _map(Object? value) {
  if (value is Map) return Map<Object?, Object?>.from(value);
  throw const AndroidSafException(
    'INVALID_RESPONSE',
    'Expected a platform map',
  );
}

List<Object?> _list(Object? value) {
  if (value is List) return value;
  throw const AndroidSafException(
    'INVALID_RESPONSE',
    'Expected a platform list',
  );
}

String _string(Map<Object?, Object?> map, String key) =>
    map[key] is String ? map[key]! as String : '';

String _requiredString(Map<Object?, Object?> map, String key) {
  final value = _string(map, key);
  if (value.isNotEmpty) return value;
  throw AndroidSafException('INVALID_RESPONSE', 'Missing platform field: $key');
}

int _integer(Map<Object?, Object?> map, String key) =>
    map[key] is num ? (map[key]! as num).toInt() : 0;

Uri _contentUri(String value) {
  final uri = Uri.tryParse(value);
  if (uri == null || uri.scheme != 'content' || uri.authority.isEmpty) {
    throw const AndroidSafException(
      'INVALID_URI',
      'A content:// URI is required',
    );
  }
  return uri;
}

void _externalAudioUri(Uri uri) {
  if (uri.toString().length > 16384 ||
      uri.userInfo.isNotEmpty ||
      uri.hasFragment ||
      uri.path.isEmpty ||
      (uri.scheme != 'content' && uri.scheme != 'file') ||
      (uri.scheme == 'content' && uri.authority.isEmpty) ||
      (uri.scheme == 'file' &&
          (!uri.path.startsWith('/') ||
              uri.hasQuery ||
              (uri.authority.isNotEmpty && uri.authority != 'localhost')))) {
    throw const AndroidSafException('INVALID_URI', '仅支持本机 file/content 音频地址');
  }
}
