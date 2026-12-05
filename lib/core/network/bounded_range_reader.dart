import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import '../../features/playback/domain/playback_source.dart';

/// Deliberately contains no URL, header values, or raw transport exception.
final class CloudMetadataReadException implements Exception {
  const CloudMetadataReadException(
    this.reason, {
    this.cancelled = false,
    this.expiredSource = false,
  });

  final String reason;
  final bool cancelled;
  final bool expiredSource;

  @override
  String toString() => 'CloudMetadataReadException: $reason';
}

/// A per-track, bounded HTTP byte reader. A server ignoring Range is rejected
/// before consuming its body; redirects retain the bound UA but drop credentials
/// when changing origin. No request URI is ever included in an exception.
abstract interface class MetadataByteReader {
  int get totalSize;
  Future<Uint8List> read(int start, int length);
}

final class BoundedRangeReader implements MetadataByteReader {
  BoundedRangeReader({
    required this.client,
    required this.source,
    this.expectedSize = 0,
    this.maxBytes = 8 * 1024 * 1024,
    this.maxRequests = 48,
    this.timeout = const Duration(seconds: 12),
    this.isCancelled,
  }) : _deadline = DateTime.now().add(timeout);

  final http.Client client;
  final PlaybackSource source;
  final int expectedSize;
  final int maxBytes;
  final int maxRequests;
  final Duration timeout;
  final bool Function()? isCancelled;
  final DateTime _deadline;
  final _segments = <({int start, Uint8List bytes})>[];
  int? _totalSize;
  int _received = 0;
  int _requests = 0;

  @override
  int get totalSize => _totalSize ?? expectedSize;

  void checkCancelled() {
    if (isCancelled?.call() ?? false) {
      throw const CloudMetadataReadException('cancelled', cancelled: true);
    }
    if (!DateTime.now().isBefore(_deadline)) {
      throw const CloudMetadataReadException('metadata request timed out');
    }
  }

  @override
  Future<Uint8List> read(int start, int length) async {
    checkCancelled();
    if (start < 0 || length <= 0 || length > maxBytes) {
      throw const CloudMetadataReadException('invalid metadata range');
    }
    final knownSize = totalSize;
    if (knownSize > 0 && start >= knownSize) {
      throw const CloudMetadataReadException('metadata range exceeds file');
    }
    final wanted = knownSize > 0 ? math.min(length, knownSize - start) : length;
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
    if (_received + wanted > maxBytes) {
      throw const CloudMetadataReadException('metadata byte budget exceeded');
    }

    var uri = source.uri;
    var headers = Map<String, String>.from(source.headers);
    for (var redirects = 0; redirects <= 3; redirects++) {
      checkCancelled();
      if (++_requests > maxRequests) {
        throw const CloudMetadataReadException(
          'metadata request limit reached',
        );
      }
      if ((uri.scheme != 'https' && uri.scheme != 'http') ||
          uri.host.isEmpty ||
          uri.userInfo.isNotEmpty) {
        throw const CloudMetadataReadException(
          'unsupported metadata transport',
        );
      }
      final abort = Completer<void>();
      final cancellationPoll = Timer.periodic(
        const Duration(milliseconds: 40),
        (_) {
          if ((isCancelled?.call() ?? false) && !abort.isCompleted) {
            abort.complete();
          }
        },
      );
      final remaining = _deadline.difference(DateTime.now());
      final deadline = Timer(remaining, () {
        if (!abort.isCompleted) abort.complete();
      });
      StreamSubscription<List<int>>? bodySubscription;
      Future<http.StreamedResponse>? pendingResponse;
      var receivedResponse = false;
      Future<T> untilAborted<T>(Future<T> operation) => Future.any([
        operation,
        abort.future.then<T>((_) {
          checkCancelled();
          throw const CloudMetadataReadException('metadata request timed out');
        }),
      ]);
      try {
        final request = http.AbortableRequest(
          'GET',
          uri,
          abortTrigger: abort.future,
        )..followRedirects = false;
        request.headers.addAll(headers);
        request.headers['Range'] = 'bytes=$start-${start + wanted - 1}';
        request.headers['Accept-Encoding'] = 'identity';
        pendingResponse = client.send(request);
        final response = await untilAborted(pendingResponse);
        receivedResponse = true;
        if ({301, 302, 303, 307, 308}.contains(response.statusCode)) {
          bodySubscription = response.stream.listen(
            null,
            onError: (Object _) {},
          );
          await _cancelBody(bodySubscription);
          final location = response.headers['location'];
          if (location == null || redirects == 3) {
            throw const CloudMetadataReadException('invalid metadata redirect');
          }
          final next = uri.resolve(location);
          if (next.origin != uri.origin) {
            headers = Map.fromEntries(
              headers.entries.where(
                (entry) =>
                    entry.key.toLowerCase() != 'authorization' &&
                    entry.key.toLowerCase() != 'cookie',
              ),
            );
          }
          uri = next;
          continue;
        }
        if (response.statusCode != 206) {
          bodySubscription = response.stream.listen(
            null,
            onError: (Object _) {},
          );
          await _cancelBody(bodySubscription);
          throw CloudMetadataReadException(
            'server did not return a partial metadata response',
            expiredSource:
                response.statusCode == 401 || response.statusCode == 403,
          );
        }
        final encoding = response.headers['content-encoding'];
        final match = RegExp(r'^bytes (\d+)-(\d+)/(\d+)$')
            .firstMatch(response.headers['content-range'] ?? '');
        if (match == null || (encoding != null && encoding != 'identity')) {
          bodySubscription = response.stream.listen(
            null,
            onError: (Object _) {},
          );
          await _cancelBody(bodySubscription);
          throw const CloudMetadataReadException('invalid partial response');
        }
        final actualStart = int.parse(match[1]!);
        final actualEnd = int.parse(match[2]!);
        final size = int.parse(match[3]!);
        final responseLength = actualEnd - actualStart + 1;
        if (actualStart != start ||
            size <= start ||
            actualEnd != math.min(start + wanted, size) - 1 ||
            responseLength <= 0 ||
            responseLength > wanted ||
            (expectedSize > 0 && size != expectedSize) ||
            (_totalSize != null && size != _totalSize) ||
            (response.contentLength != null &&
                response.contentLength != responseLength)) {
          bodySubscription = response.stream.listen(
            null,
            onError: (Object _) {},
          );
          await _cancelBody(bodySubscription);
          throw const CloudMetadataReadException(
            'inconsistent partial response',
          );
        }
        _totalSize = size;
        final bytes = BytesBuilder(copy: false);
        final complete = Completer<void>();
        bodySubscription = response.stream.listen(
          (chunk) {
            if (complete.isCompleted) return;
            if ((isCancelled?.call() ?? false) ||
                bytes.length + chunk.length > responseLength ||
                _received + chunk.length > maxBytes) {
              complete.completeError(
                CloudMetadataReadException(
                  'metadata stream cancelled or exceeded its byte budget',
                  cancelled: isCancelled?.call() ?? false,
                ),
              );
              if (!abort.isCompleted) abort.complete();
              return;
            }
            _received += chunk.length;
            bytes.add(chunk);
          },
          onError: (Object error, StackTrace stack) {
            if (!complete.isCompleted) {
              complete.completeError(
                const CloudMetadataReadException('metadata transport failed'),
              );
            }
          },
          onDone: () {
            if (!complete.isCompleted) complete.complete();
          },
        );
        await untilAborted(complete.future);
        checkCancelled();
        if (bytes.length != responseLength) {
          throw const CloudMetadataReadException('truncated metadata response');
        }
        final data = bytes.takeBytes();
        _segments.add((start: start, bytes: data));
        return data;
      } on CloudMetadataReadException {
        rethrow;
      } catch (_) {
        checkCancelled();
        throw const CloudMetadataReadException('metadata transport failed');
      } finally {
        cancellationPoll.cancel();
        deadline.cancel();
        if (!abort.isCompleted) abort.complete();
        await _cancelBody(bodySubscription);
        if (!receivedResponse && pendingResponse != null) {
          // Custom clients may ignore AbortableRequest. Dispose a late response
          // without awaiting it or exposing its transport exception to the zone.
          unawaited(
            pendingResponse.then<void>((response) async {
              try {
                final body = response.stream.listen(
                  null,
                  onError: (Object _) {},
                );
                await _cancelBody(body);
              } catch (_) {
                // Discarding an unclaimed response must never escape to the zone.
              }
            }, onError: (Object _, StackTrace _) {}),
          );
        }
      }
    }
    throw const CloudMetadataReadException('metadata redirect limit reached');
  }

  static Future<void> _cancelBody(
    StreamSubscription<List<int>>? subscription,
  ) async {
    try {
      // A non-cooperative test/custom stream must not hold cancellation forever.
      await subscription?.cancel().timeout(const Duration(milliseconds: 200));
    } catch (_) {
      // Raw cancellation exceptions can contain a signed source URI.
    }
  }
}
