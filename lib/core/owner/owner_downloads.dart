import 'dart:async';
import 'dart:convert';

import '../../features/offline/data/offline_owner_endpoint.dart';
import '../../features/offline/domain/offline_download.dart';
import '../../features/offline/domain/offline_media_store.dart';
import '../../features/offline/domain/offline_owner_protocol.dart';
import '../../features/offline/domain/offline_content_verification.dart';
import '../../features/library/domain/media_content_verification.dart';
import '../../features/library/domain/music_track.dart';
import '../../features/playback/domain/playback_source.dart';
import 'owner_model_codec.dart';
import 'owner_rpc.dart';
import 'owner_wire.dart';

final class NativeOfflineOwnerConnection
    implements OfflineOwnerConnection, OfflineContentReader {
  NativeOfflineOwnerConnection(this._rpc) {
    _subscription = _rpc.events.listen(
      (event) {
        if (_detached) return;
        if (const {
          'disconnected',
          'closed',
          'unavailable',
        }.contains(event.kind)) {
          _contentConnectionRevision++;
        }
        if (event.kind == 'downloads' ||
            event.kind == 'account' ||
            event.kind == 'connected') {
          _invalidations.add(null);
        } else if (event.kind == 'closed' || event.kind == 'disconnected') {
          _invalidations.addError(const OwnerUnavailableException());
        }
      },
      onError: (Object _) =>
          _invalidations.addError(const OwnerUnavailableException()),
    );
  }
  final OwnerRpc _rpc;
  final _invalidations = StreamController<void>.broadcast();
  late final StreamSubscription<OwnerRpcEvent> _subscription;
  bool _detached = false;
  int _contentConnectionRevision = 0;
  @override
  Stream<void> get invalidations => _invalidations.stream;
  void _check() {
    if (_detached) throw const OwnerUnavailableException();
  }

  @override
  Future<OfflineOwnerPage> readPage({
    String? snapshotId,
    int offset = 0,
  }) async {
    _check();
    final value = await _rpc.call('downloads.page', {
      'snapshotId': snapshotId,
      'offset': offset,
    });
    _check();
    return _DownloadCodec.readPage(value);
  }

  @override
  Future<void> releaseSnapshot(String snapshotId) async {
    _check();
    await _rpc.call('downloads.release', {'snapshotId': snapshotId});
  }

  @override
  Future<OfflineOwnerReceipt> execute(OfflineOwnerCommand command) async {
    _check();
    final value = await _rpc.call(
      'downloads.execute',
      _DownloadCodec.command(command),
    );
    _check();
    return _DownloadCodec.readReceipt(value, command.operation);
  }

  @override
  Future<OfflineContentObservation> verifyOfflineContent(
    MusicTrack selectedTarget, {
    required MediaContentFingerprint expected,
    bool Function()? isCancelled,
  }) async {
    _check();
    final rpc = _rpc;
    if (rpc is OwnerRpcReady) await (rpc as OwnerRpcReady).ensureConnected();
    _check();
    final boot = rpc.bootId;
    final revision = _contentConnectionRevision;
    bool cancelled() =>
        _detached ||
        rpc.isClosed ||
        rpc.bootId != boot ||
        revision != _contentConnectionRevision ||
        (isCancelled?.call() ?? false);
    if (cancelled()) {
      throw const MediaContentVerificationException(
        MediaContentVerificationFailure.cancelled,
      );
    }
    final result = await rpc.call('downloads.verifyMedia', {
      'track': OwnerModelCodec.track(selectedTarget),
      'expected': expected.toJson(),
    }, isCancelled: cancelled);
    if (cancelled()) {
      throw const MediaContentVerificationException(
        MediaContentVerificationFailure.cancelled,
      );
    }
    if (result.containsKey('failure')) {
      OwnerModelCodec.fields(result, {'failure'});
      final failure = MediaContentVerificationFailure.values
          .where((item) => item.name == result['failure'])
          .firstOrNull;
      if (failure == null) throw const OwnerProtocolException();
      throw MediaContentVerificationException(failure);
    }
    OwnerModelCodec.fields(result, {'observation'});
    final observation = OfflineContentObservation.fromJson(
      result['observation'],
    );
    if (observation.trackId != selectedTarget.id ||
        observation.fingerprint != expected) {
      throw const OwnerProtocolException();
    }
    return OfflineContentObservation(
      trackId: observation.trackId,
      fingerprint: observation.fingerprint,
      sourceScope: {
        ...observation.sourceScope,
        'ownerBootId': boot,
        'ownerConnectionRevision': revision.toString(),
      },
    );
  }

  @override
  Future<void> detach() async {
    if (_detached) return;
    _detached = true;
    await _subscription.cancel();
    await _invalidations.close();
  }
}

/// Each native lease gets a typed endpoint connection. Its bounded command
/// ledger canonicalizes envelopes before constructing objects, preserving the
/// typed endpoint's duplicate-object contract without replaying lost ACKs.
final class OwnerDownloadsHandler implements OwnerRpcHandler {
  OwnerDownloadsHandler({required this._endpoint, required this._emit});
  final OfflineOwnerEndpoint _endpoint;
  final void Function(String connectionId, OwnerRpcEvent) _emit;
  final _connections = <String, OfflineOwnerConnection>{};
  final _subscriptions = <String, StreamSubscription<void>>{};
  final _commands = <String, Map<String, _DownloadCommand>>{};
  final _retiredCounters = <String, Map<String, int>>{};
  bool _closed = false;
  @override
  bool accepts(String operation) => const {
    'downloads.page',
    'downloads.release',
    'downloads.execute',
    'downloads.verifyMedia',
  }.contains(operation);
  OfflineOwnerConnection _connection(String id) =>
      _connections.putIfAbsent(id, () {
        if (_closed) throw const OwnerUnavailableException();
        final connection = _endpoint.attach();
        _subscriptions[id] = connection.invalidations.listen(
          (_) => _emit(id, const OwnerRpcEvent('downloads', {})),
        );
        return connection;
      });
  @override
  Future<Map<String, Object?>> handle(
    String operation,
    Map<String, Object?> payload,
    OwnerCallContext context,
  ) async {
    final connection = _connection(context.connectionId);
    switch (operation) {
      case 'downloads.page':
        OwnerModelCodec.fields(payload, {'snapshotId', 'offset'});
        final rawId = payload['snapshotId'];
        if (rawId != null && rawId is! String) {
          throw const OwnerProtocolException();
        }
        return _DownloadCodec.page(
          await connection.readPage(
            snapshotId: rawId as String?,
            offset: OwnerModelCodec.integer(
              payload,
              'offset',
              max: OfflineOwnerPage.maximumEntries,
            ),
          ),
        );
      case 'downloads.release':
        OwnerModelCodec.fields(payload, {'snapshotId'});
        await connection.releaseSnapshot(
          OwnerModelCodec.text(payload, 'snapshotId', maxLength: 128),
        );
        return {};
      case 'downloads.verifyMedia':
        OwnerModelCodec.fields(payload, {'track', 'expected'});
        if (connection is! OfflineContentReader) {
          throw const OwnerUnavailableException();
        }
        final target = OwnerModelCodec.readTrack(payload['track']);
        final expected = MediaContentFingerprint.fromJson(payload['expected']);
        try {
          final observation = await (connection as OfflineContentReader)
              .verifyOfflineContent(
                target,
                expected: expected,
                isCancelled: context.isCancelled,
              );
          return {'observation': observation.toJson()};
        } on MediaContentVerificationException catch (error) {
          return {'failure': error.failure.name};
        }
      case 'downloads.execute':
        final decoded = _DownloadCodec.readCommand(payload);
        final canonical = jsonEncode(_DownloadCodec.command(decoded));
        final ledger = _commands.putIfAbsent(context.connectionId, () => {});
        var record = ledger[decoded.commandId];
        if (record != null && record.canonical != canonical) {
          throw const OwnerProtocolException();
        }
        if (record == null) {
          final retired = _retiredCounters.putIfAbsent(
            context.connectionId,
            () => {},
          );
          final counter = _counter(decoded.commandId);
          if (counter != null && counter.$2 <= (retired[counter.$1] ?? 0)) {
            throw const OwnerProtocolException();
          }
          while (ledger.length >= 256) {
            final expired = ledger.entries
                .where(
                  (entry) =>
                      entry.value.finished && _counter(entry.key) != null,
                )
                .firstOrNull;
            if (expired == null) throw const OwnerUnavailableException();
            final identity = _counter(expired.key)!;
            if (!retired.containsKey(identity.$1) && retired.length >= 32) {
              throw const OwnerUnavailableException();
            }
            final old = retired[identity.$1] ?? 0;
            if (identity.$2 > old) retired[identity.$1] = identity.$2;
            ledger.remove(expired.key);
          }
          record = _DownloadCommand(canonical, decoded);
          ledger[decoded.commandId] = record;
        }
        try {
          return _DownloadCodec.receipt(
            await connection.execute(record.command),
            decoded.operation,
          );
        } finally {
          record.finished = true;
        }
      default:
        throw const OwnerProtocolException();
    }
  }

  Future<void> detach(String connectionId) async {
    await _subscriptions.remove(connectionId)?.cancel();
    await _connections.remove(connectionId)?.detach();
    _commands.remove(connectionId);
    _retiredCounters.remove(connectionId);
  }

  Future<void> close() async {
    _closed = true;
    await Future.wait([
      for (final id in _connections.keys.toList()) detach(id),
    ]);
  }
}

(String, int)? _counter(String id) {
  final colon = id.lastIndexOf(':');
  if (colon <= 0 || colon == id.length - 1) return null;
  final value = int.tryParse(id.substring(colon + 1));
  if (value == null || value <= 0 || value > OwnerWire.maximumInteger) {
    return null;
  }
  return (id.substring(0, colon), value);
}

final class _DownloadCommand {
  _DownloadCommand(this.canonical, this.command);
  final String canonical;
  final OfflineOwnerCommand command;
  bool finished = false;
}

abstract final class _DownloadCodec {
  static int? nullableInteger(Map<String, Object?> value, String key) =>
      value[key] == null ? null : OwnerModelCodec.integer(value, key);
  static Map<String, Object?> identity(OfflineOwnerIdentity value) => {
    'bootId': value.bootId,
    'authorizationGeneration': value.authorizationGeneration,
    'accountId': value.accountId,
    'accountScopeKnown': value.accountScopeKnown,
  };
  static OfflineOwnerIdentity readIdentity(Object? value) {
    final map = OwnerModelCodec.object(value);
    OwnerModelCodec.fields(map, {
      'bootId',
      'authorizationGeneration',
      'accountId',
      if (map.containsKey('accountScopeKnown')) 'accountScopeKnown',
    });
    if (map['accountId'] != null && map['accountId'] is! String) {
      throw const OwnerProtocolException();
    }
    return OfflineOwnerIdentity(
      bootId: OwnerModelCodec.text(map, 'bootId', maxLength: 128),
      authorizationGeneration: OwnerModelCodec.integer(
        map,
        'authorizationGeneration',
      ),
      accountId: map['accountId'] as String?,
      accountScopeKnown: map.containsKey('accountScopeKnown')
          ? OwnerModelCodec.boolean(map, 'accountScopeKnown')
          : true,
    );
  }

  static Map<String, Object?> command(OfflineOwnerCommand value) => {
    'commandId': value.commandId,
    'identity': identity(value.identity),
    'operation': value.operation.name,
    'entryId': value.entryId,
    'tracks': value.tracks.map(OwnerModelCodec.track).toList(),
    'storageQuotaBytes': value.storageQuotaBytes,
  };
  static OfflineOwnerCommand readCommand(Map<String, Object?> map) {
    OwnerModelCodec.fields(map, {
      'commandId',
      'identity',
      'operation',
      'entryId',
      'tracks',
      'storageQuotaBytes',
    });
    final operation = OfflineOwnerOperation.values
        .where((value) => value.name == map['operation'])
        .firstOrNull;
    if (operation == null ||
        (map['entryId'] != null && map['entryId'] is! String)) {
      throw const OwnerProtocolException();
    }
    final tracks = OwnerModelCodec.list(map['tracks']);
    if (tracks.length > OfflineOwnerPage.maximumEntries) {
      throw const OwnerProtocolException();
    }
    return OfflineOwnerCommand(
      commandId: OwnerModelCodec.text(map, 'commandId', maxLength: 128),
      identity: readIdentity(map['identity']),
      operation: operation,
      entryId: map['entryId'] as String?,
      tracks: tracks.map(OwnerModelCodec.readTrack),
      storageQuotaBytes: nullableInteger(map, 'storageQuotaBytes'),
    );
  }

  static Map<String, Object?> entry(OfflineDownload value) => {
    'id': value.id,
    'accountId': value.accountId,
    'authorizationGeneration': value.authorizationGeneration,
    'track': OwnerModelCodec.track(value.track),
    'status': value.status.name,
    'intent': value.intent.name,
    'intentRevision': value.intentRevision,
    'queueOrdinal': value.queueOrdinal,
    'executionAttempt': value.executionAttempt,
    'filePath': value.filePath,
    'mediaReference': value.mediaReference?.toJson(),
    'receivedBytes': value.receivedBytes,
    'totalBytes': value.totalBytes,
    'errorMessage': value.errorMessage == null ? null : '下载未完成，请检查网络或存储后重试',
    'contentSha1': value.contentSha1,
    'systemInterrupted': value.systemInterrupted,
  };
  static OfflineDownload readEntry(Object? value) {
    final map = OwnerModelCodec.object(value);
    OwnerModelCodec.fields(map, {
      'id',
      'accountId',
      'authorizationGeneration',
      'track',
      'status',
      'intent',
      'intentRevision',
      'queueOrdinal',
      'executionAttempt',
      'filePath',
      'mediaReference',
      'receivedBytes',
      'totalBytes',
      'errorMessage',
      'contentSha1',
      'systemInterrupted',
    });
    final status = OfflineDownloadStatus.values
        .where((value) => value.name == map['status'])
        .firstOrNull;
    final error = map['errorMessage'];
    final intent = OfflineDownloadIntent.values
        .where((value) => value.name == map['intent'])
        .firstOrNull;
    final generation = nullableInteger(map, 'authorizationGeneration');
    final mediaReference = map['mediaReference'] == null
        ? null
        : OfflineMediaReference.fromJson(map['mediaReference']);
    if (status == null ||
        intent == null ||
        (error != null && error is! String) ||
        generation == 0 ||
        (mediaReference != null &&
            (mediaReference.byteSize != map['receivedBytes'] ||
                mediaReference.sha1 != map['contentSha1']))) {
      throw const OwnerProtocolException();
    }
    return OfflineDownload(
      id: OwnerModelCodec.text(map, 'id'),
      accountId: OwnerModelCodec.text(map, 'accountId'),
      authorizationGeneration: generation,
      track: OwnerModelCodec.readTrack(map['track']),
      status: status,
      intent: intent,
      intentRevision: OwnerModelCodec.integer(map, 'intentRevision'),
      queueOrdinal: OwnerModelCodec.integer(map, 'queueOrdinal'),
      executionAttempt: OwnerModelCodec.integer(map, 'executionAttempt'),
      filePath: OwnerModelCodec.text(map, 'filePath'),
      mediaReference: mediaReference,
      receivedBytes: OwnerModelCodec.integer(map, 'receivedBytes'),
      totalBytes: OwnerModelCodec.integer(map, 'totalBytes'),
      errorMessage: error as String?,
      contentSha1: OwnerModelCodec.text(map, 'contentSha1'),
      systemInterrupted: OwnerModelCodec.boolean(map, 'systemInterrupted'),
    );
  }

  static Map<String, Object?> page(OfflineOwnerPage value) {
    final entries = <Map<String, Object?>>[];
    var bytes = 0;
    for (final download in value.entries) {
      final encoded = entry(download);
      final size = utf8.encode(jsonEncode(encoded)).length + 1;
      if (bytes + size > OwnerWire.maximumMessageBytes - 64 * 1024) {
        if (entries.isEmpty) throw const OwnerProtocolException();
        break;
      }
      entries.add(encoded);
      bytes += size;
    }
    return {
      'snapshotId': value.snapshotId,
      'identity': identity(value.identity),
      'revision': value.revision,
      'catalogRevision': value.catalogRevision,
      'offset': value.offset,
      'totalEntries': value.totalEntries,
      'entries': entries,
      'storageQuotaBytes': value.storageQuotaBytes,
      'storageCommittedBytes': value.storageCommittedBytes,
    };
  }

  static OfflineOwnerPage readPage(Map<String, Object?> map) {
    OwnerModelCodec.fields(map, {
      'snapshotId',
      'identity',
      'revision',
      'catalogRevision',
      'offset',
      'totalEntries',
      'entries',
      'storageQuotaBytes',
      'storageCommittedBytes',
    });
    final entries = OwnerModelCodec.list(map['entries']);
    if (entries.length > OfflineOwnerPage.pageSize) {
      throw const OwnerProtocolException();
    }
    return OfflineOwnerPage(
      snapshotId: OwnerModelCodec.text(map, 'snapshotId', maxLength: 128),
      identity: readIdentity(map['identity']),
      revision: OwnerModelCodec.integer(map, 'revision'),
      catalogRevision: nullableInteger(map, 'catalogRevision'),
      offset: OwnerModelCodec.integer(
        map,
        'offset',
        max: OfflineOwnerPage.maximumEntries,
      ),
      totalEntries: OwnerModelCodec.integer(
        map,
        'totalEntries',
        max: OfflineOwnerPage.maximumEntries,
      ),
      entries: entries.map(readEntry),
      storageQuotaBytes: nullableInteger(map, 'storageQuotaBytes'),
      storageCommittedBytes: OwnerModelCodec.integer(
        map,
        'storageCommittedBytes',
      ),
    );
  }

  static Map<String, Object?> receipt(
    OfflineOwnerReceipt value,
    OfflineOwnerOperation operation,
  ) => {
    'commandId': value.commandId,
    'identity': identity(value.identity),
    'revision': value.revision,
    'catalogRevision': value.catalogRevision,
    'value': switch (value.value) {
      final OfflineEnqueueBatchResult batch => {
        'accepted': batch.accepted,
        'skipped': batch.skipped,
        'failed': batch.failed,
      },
      final PlaybackSource source => OwnerModelCodec.source(source),
      null => null,
      _ => throw const OwnerProtocolException(),
    },
  };
  static OfflineOwnerReceipt readReceipt(
    Map<String, Object?> map,
    OfflineOwnerOperation operation,
  ) {
    OwnerModelCodec.fields(map, {
      'commandId',
      'identity',
      'revision',
      'catalogRevision',
      'value',
    });
    final raw = map['value'];
    final Object? value;
    if (operation == OfflineOwnerOperation.enqueueBatch) {
      final batch = OwnerModelCodec.object(raw);
      OwnerModelCodec.fields(batch, {'accepted', 'skipped', 'failed'});
      value = OfflineEnqueueBatchResult(
        accepted: OwnerModelCodec.integer(batch, 'accepted'),
        skipped: OwnerModelCodec.integer(batch, 'skipped'),
        failed: OwnerModelCodec.integer(batch, 'failed'),
      );
    } else if (operation == OfflineOwnerOperation.resolveLocalSource &&
        raw != null) {
      value = OwnerModelCodec.readSource(raw);
    } else {
      if (raw != null) throw const OwnerProtocolException();
      value = null;
    }
    return OfflineOwnerReceipt(
      commandId: OwnerModelCodec.text(map, 'commandId', maxLength: 128),
      identity: readIdentity(map['identity']),
      revision: OwnerModelCodec.integer(map, 'revision'),
      catalogRevision: nullableInteger(map, 'catalogRevision'),
      value: value,
    );
  }
}
