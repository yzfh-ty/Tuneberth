import 'dart:async';

import '../domain/offline_download.dart';
import '../domain/offline_downloads.dart';
import '../domain/offline_owner_protocol.dart';
import '../domain/offline_content_verification.dart';
import '../../library/domain/media_content_verification.dart';
import '../../library/domain/music_track.dart';

/// Download-side boundary reusable by an in-process connection or a native RPC
/// adapter. The host still owns authentication, execution permits and shutdown.
/// No second manager is constructed when a UI attaches or detaches.
final class OfflineOwnerEndpoint {
  OfflineOwnerEndpoint({
    required this._downloads,
    required this._identity,
    this._catalogRevision,
  }) {
    _downloads.addListener(_changed);
  }

  final OfflineDownloads _downloads;
  final OfflineOwnerIdentity Function() _identity;
  final Future<int> Function()? _catalogRevision;
  final _connections = <_LocalConnection>{};
  var _revision = 0;
  var _connectionId = 0;
  bool _closed = false;

  OfflineOwnerConnection attach() {
    if (_closed) throw const OfflineDownloadsUnavailableException();
    final connection = _LocalConnection(this, ++_connectionId);
    _connections.add(connection);
    return connection;
  }

  /// The account host calls this even when no download row changed. Access
  /// token rotation alone does not change authorization generation.
  void authorityChanged() => _changed();

  void _changed() {
    if (_closed) return;
    _revision++;
    for (final connection in _connections.toList()) {
      connection._invalidate();
    }
  }

  /// Disconnect adapters only. The composition root drains and closes the
  /// actual runtime explicitly, after its worker/account references are gone.
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _downloads.removeListener(_changed);
    await Future.wait([
      for (final item in _connections.toList()) item.detach(),
    ]);
  }
}

final class _LocalConnection
    implements OfflineOwnerConnection, OfflineContentReader {
  _LocalConnection(this.owner, this.id);

  final OfflineOwnerEndpoint owner;
  final int id;
  final _events = StreamController<void>.broadcast();
  final _snapshots = <String, _FrozenSnapshot>{};
  final Map<String, _CommandRecord> _receipts = {};
  final _contentReads = <Future<void>>{};
  var _snapshotId = 0;
  var _pendingCommands = 0;
  bool _detached = false;

  @override
  Stream<void> get invalidations => _events.stream;

  void _invalidate() {
    if (!_detached) _events.add(null);
  }

  void _check() {
    if (_detached ||
        owner._closed ||
        owner._downloads.connectionState != OfflineConnectionState.ready) {
      throw const OfflineDownloadsUnavailableException();
    }
  }

  @override
  Future<OfflineOwnerPage> readPage({
    String? snapshotId,
    int offset = 0,
  }) async {
    _check();
    final _FrozenSnapshot snapshot;
    final String key;
    if (snapshotId == null) {
      if (offset != 0 || _snapshots.length >= 2) {
        throw const OfflineOwnerProtocolException();
      }
      final entries = owner._downloads.entries;
      if (entries.length > OfflineOwnerPage.maximumEntries) {
        throw const OfflineOwnerProtocolException();
      }
      final identity = owner._identity();
      final revision = owner._revision;
      final quota = owner._downloads.storageQuotaBytes;
      final committed = owner._downloads.storageCommittedBytes;
      final catalogRevision = owner._catalogRevision == null
          ? null
          : await _readCatalogRevision(identity, revision);
      _checkCatalogRead(identity, revision, catalogRevision);
      // Another pending read can acquire a pin while SQLite is being read.
      if (_snapshots.length >= 2) {
        throw const OfflineOwnerProtocolException();
      }
      snapshot = _FrozenSnapshot(
        identity: identity,
        revision: revision,
        catalogRevision: catalogRevision,
        entries: entries,
        quota: quota,
        committed: committed,
      );
      key = '$id:${++_snapshotId}';
      _snapshots[key] = snapshot;
    } else {
      key = snapshotId;
      final found = _snapshots[key];
      if (found == null) throw const OfflineOwnerProtocolException();
      snapshot = found;
    }
    if (offset < 0 ||
        offset > snapshot.entries.length ||
        !snapshot.identity.matches(owner._identity())) {
      throw const OfflineOwnerProtocolException();
    }
    final end = (offset + OfflineOwnerPage.pageSize).clamp(
      0,
      snapshot.entries.length,
    );
    return OfflineOwnerPage(
      snapshotId: key,
      identity: snapshot.identity,
      revision: snapshot.revision,
      catalogRevision: snapshot.catalogRevision,
      offset: offset,
      totalEntries: snapshot.entries.length,
      entries: snapshot.entries.sublist(offset, end),
      storageQuotaBytes: snapshot.quota,
      storageCommittedBytes: snapshot.committed,
    );
  }

  Future<int?> _readCatalogRevision(
    OfflineOwnerIdentity identity,
    int revision,
  ) async {
    final reader = owner._catalogRevision;
    final catalogRevision = await reader!();
    _checkCatalogRead(identity, revision, catalogRevision);
    return catalogRevision;
  }

  void _checkCatalogRead(
    OfflineOwnerIdentity identity,
    int revision,
    int? catalogRevision,
  ) {
    _check();
    if (!identity.matches(owner._identity()) ||
        revision != owner._revision ||
        (catalogRevision != null && catalogRevision < 0)) {
      throw const OfflineOwnerProtocolException();
    }
  }

  @override
  Future<void> releaseSnapshot(String snapshotId) async {
    _snapshots.remove(snapshotId);
  }

  @override
  Future<OfflineContentObservation> verifyOfflineContent(
    MusicTrack selectedTarget, {
    required MediaContentFingerprint expected,
    bool Function()? isCancelled,
  }) async {
    _check();
    final source = owner._downloads;
    if (source is! OfflineContentReader) {
      throw const MediaContentVerificationException(
        MediaContentVerificationFailure.unavailable,
      );
    }
    final settled = Completer<void>();
    _contentReads.add(settled.future);
    bool cancelled() =>
        _detached || owner._closed || (isCancelled?.call() ?? false);
    try {
      if (cancelled()) {
        throw const MediaContentVerificationException(
          MediaContentVerificationFailure.cancelled,
        );
      }
      final observation = await (source as OfflineContentReader)
          .verifyOfflineContent(
            selectedTarget,
            expected: expected,
            isCancelled: cancelled,
          );
      _check();
      if (cancelled()) {
        throw const MediaContentVerificationException(
          MediaContentVerificationFailure.cancelled,
        );
      }
      return OfflineContentObservation(
        trackId: observation.trackId,
        fingerprint: observation.fingerprint,
        sourceScope: {
          ...observation.sourceScope,
          'endpointConnection': id.toString(),
        },
      );
    } finally {
      _contentReads.remove(settled.future);
      settled.complete();
    }
  }

  @override
  Future<OfflineOwnerReceipt> execute(OfflineOwnerCommand command) {
    _check();
    if (command.commandId.isEmpty || command.commandId.length > 128) {
      throw const OfflineOwnerProtocolException();
    }
    if (!command.identity.matches(owner._identity())) {
      throw const OfflineOwnerProtocolException();
    }
    final existing = _receipts[command.commandId];
    if (existing != null) {
      // Adapters must reuse the immutable envelope on an in-process duplicate.
      // A native adapter verifies the canonical serialized envelope first.
      if (!identical(existing.command, command)) {
        throw const OfflineOwnerProtocolException();
      }
      return existing.future;
    }
    if (_pendingCommands >= 32) {
      throw const OfflineDownloadsUnavailableException();
    }
    final completion = Completer<OfflineOwnerReceipt>();
    final record = _CommandRecord(command, completion.future);
    _receipts[command.commandId] = record;
    _pendingCommands++;
    unawaited(_perform(command, completion, record));
    return completion.future;
  }

  Future<void> _perform(
    OfflineOwnerCommand command,
    Completer<OfflineOwnerReceipt> completion,
    _CommandRecord record,
  ) async {
    try {
      final downloads = owner._downloads;
      final tracks = command.tracks;
      final operation = command.operation;
      final needsAccount =
          const {
            OfflineOwnerOperation.enqueue,
            OfflineOwnerOperation.enqueueBatch,
            OfflineOwnerOperation.resume,
            OfflineOwnerOperation.retry,
          }.contains(operation) ||
          (operation == OfflineOwnerOperation.resolveLocalSource &&
              tracks.any((track) => track.isCloud));
      if (needsAccount && !command.identity.hasAccountAuthority) {
        throw const OfflineOwnerProtocolException();
      }
      final needsTrack =
          operation == OfflineOwnerOperation.enqueue ||
          operation == OfflineOwnerOperation.resolveLocalSource;
      final needsId = const {
        OfflineOwnerOperation.pause,
        OfflineOwnerOperation.resume,
        OfflineOwnerOperation.cancel,
        OfflineOwnerOperation.retry,
        OfflineOwnerOperation.remove,
      }.contains(operation);
      if ((needsTrack && tracks.length != 1) ||
          (!needsTrack &&
              operation != OfflineOwnerOperation.enqueueBatch &&
              tracks.isNotEmpty) ||
          (needsId && (command.entryId?.isEmpty ?? true)) ||
          tracks.length > OfflineOwnerPage.maximumEntries) {
        throw const OfflineOwnerProtocolException();
      }
      Object? value;
      switch (operation) {
        case OfflineOwnerOperation.enqueue:
          await downloads.enqueue(tracks.single);
        case OfflineOwnerOperation.enqueueBatch:
          value = await downloads.enqueueBatch(tracks);
        case OfflineOwnerOperation.pause:
          await downloads.pause(command.entryId!);
        case OfflineOwnerOperation.resume:
          await downloads.resume(command.entryId!);
        case OfflineOwnerOperation.cancel:
          await downloads.cancel(command.entryId!);
        case OfflineOwnerOperation.retry:
          await downloads.retry(command.entryId!);
        case OfflineOwnerOperation.remove:
          await downloads.remove(command.entryId!);
        case OfflineOwnerOperation.setQuota:
          await downloads.setStorageQuotaBytes(command.storageQuotaBytes);
        case OfflineOwnerOperation.resolveLocalSource:
          value = await downloads.resolveLocalSource(tracks.single);
      }
      if (!command.identity.matches(owner._identity())) {
        throw const OfflineOwnerCommandUnconfirmedException();
      }
      final revision = owner._revision;
      final catalogRevision = owner._catalogRevision == null
          ? null
          : await _readCatalogRevision(command.identity, revision);
      _checkCatalogRead(command.identity, revision, catalogRevision);
      // An acknowledgement orders after the operation's persistence/catalog
      // future even when the implementation emits no final change notification.
      owner._changed();
      completion.complete(
        OfflineOwnerReceipt(
          commandId: command.commandId,
          identity: command.identity,
          revision: owner._revision,
          catalogRevision: catalogRevision,
          value: value,
        ),
      );
    } catch (error, stack) {
      completion.completeError(error, stack);
    } finally {
      _pendingCommands--;
      record.finished = true;
      // This is a bounded, process-local duplicate window, not a durable
      // exactly-once ledger. Mutations are never automatically replayed.
      while (_receipts.length > 256) {
        final expired = _receipts.entries
            .where((item) => item.value.finished)
            .firstOrNull;
        if (expired == null) break;
        _receipts.remove(expired.key);
      }
    }
  }

  @override
  Future<void> detach() async {
    if (_detached) return;
    _detached = true;
    owner._connections.remove(this);
    _snapshots.clear();
    _receipts.clear();
    await Future.wait(_contentReads.toList());
    await _events.close();
  }
}

final class _FrozenSnapshot {
  _FrozenSnapshot({
    required this.identity,
    required this.revision,
    required this.catalogRevision,
    required Iterable<OfflineDownload> entries,
    required this.quota,
    required this.committed,
  }) : entries = List.unmodifiable(entries);

  final OfflineOwnerIdentity identity;
  final int revision;
  final int? catalogRevision;
  final List<OfflineDownload> entries;
  final int? quota;
  final int committed;
}

final class _CommandRecord {
  _CommandRecord(this.command, this.future);

  final OfflineOwnerCommand command;
  final Future<OfflineOwnerReceipt> future;
  bool finished = false;
}
