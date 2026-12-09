import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';

import '../../library/domain/music_track.dart';
import '../../playback/domain/playback_source.dart';
import '../domain/offline_download.dart';
import '../domain/offline_downloads.dart';
import '../domain/offline_owner_protocol.dart';
import '../domain/offline_content_verification.dart';
import '../../library/domain/media_content_verification.dart';

/// UI projection of the sole download owner. No file, network or credential
/// resources are acquired here. A native connection can implement the same
/// protocol once its account authority and system scheduling are installed.
final class OfflineOwnerDownloads extends ChangeNotifier
    implements OfflineDownloads, OfflineContentVerificationSource {
  OfflineOwnerDownloads(
    OfflineOwnerConnection connection, {
    this._reloadCatalog,
  }) : _connection = connection,
       _clientId = List.generate(
         16,
         (_) => Random.secure().nextInt(256).toRadixString(16).padLeft(2, '0'),
       ).join() {
    _subscription = _connection.invalidations.listen(
      (_) {
        _dirty = true;
        if (!_confirmationRecoveryRequired) {
          unawaited(refresh().catchError((Object _) {}));
        }
      },
      onError: (Object _) => _unavailable(),
      onDone: () {
        _transportClosed = true;
        _unavailable();
      },
    );
  }

  final OfflineOwnerConnection _connection;
  final _contentReads = <Future<void>>{};
  final Future<void> Function(int minimumRevision)? _reloadCatalog;
  final String _clientId;
  late final StreamSubscription<void> _subscription;
  List<OfflineDownload> _entries = const [];
  Map<String, OfflineDownload> _byId = const {};
  final Set<String> _retiredBoots = {};
  final Map<(String, int), String?> _confirmedAccounts = {};
  final Set<String> _pendingReleases = {};
  OfflineOwnerIdentity? _identity;
  int _revision = -1;
  int? _catalogRevision;
  int? _minimumCatalogRevision;
  int? _quota;
  int _committed = 0;
  int _commandId = 0;
  OfflineConnectionState _state = OfflineConnectionState.initializing;
  String? _error;
  Future<void>? _refreshing;
  Future<void>? _detaching;
  bool _dirty = true;
  bool _closed = false;
  bool _transportClosed = false;
  bool _confirmationRecoveryRequired = false;
  int _publicationGeneration = 0;

  @override
  OfflineConnectionState get connectionState => _state;
  @override
  String? get errorMessage => _error;
  @override
  List<OfflineDownload> get entries => _entries;
  @override
  int? get storageQuotaBytes => _quota;
  @override
  int get storageCommittedBytes => _committed;

  /// Last published snapshot's durable database acknowledgement. Progress
  /// revisions alone never establish that the UI has reloaded the catalog.
  int? get catalogRevision => _catalogRevision;

  @override
  OfflineDownload? entryFor(MusicTrack track) {
    if (track.isOffline) {
      return _byId[track.id.replaceFirst('offline:', '')];
    }
    final account = _identity?.hasAccountAuthority == true
        ? _identity?.accountId
        : null;
    if (!track.isCloud || account == null || account.isEmpty) return null;
    final id = sha256
        .convert(
          utf8.encode(
            jsonEncode([
              account,
              track.id,
              track.sha1.trim().toLowerCase(),
              track.fileSize,
              track.modifiedAt,
            ]),
          ),
        )
        .toString();
    return _byId[id];
  }

  void _unavailable() {
    if (_closed) return;
    _state = OfflineConnectionState.unavailable;
    _error = '离线下载连接暂不可用，请刷新后重试';
    // Keep the last confirmed projection; an unavailable owner is not an
    // authoritative empty library and must never trigger catalog deletion.
    notifyListeners();
  }

  void _unconfirmed() {
    // An invalidation dispatched before a lost/invalid ACK is not a later
    // explicit recovery. Its pending read must not overwrite the failure with
    // ready or publish a projection which the command did not confirm.
    _confirmationRecoveryRequired = true;
    _publicationGeneration++;
    _unavailable();
  }

  Future<void> refresh() {
    if (_closed || _transportClosed) {
      return Future.error(const OfflineDownloadsUnavailableException());
    }
    final pending = _refreshing;
    if (pending != null) {
      if (_confirmationRecoveryRequired) {
        return pending
            .then<void>((_) {}, onError: (Object _) {})
            .then((_) => refresh());
      }
      return pending;
    }
    _confirmationRecoveryRequired = false;
    final completion = Completer<void>();
    _refreshing = completion.future;
    unawaited(_refresh(completion));
    return completion.future;
  }

  Future<void> _refresh(Completer<void> completion) async {
    try {
      // Initial read is mandatory. Subsequent invalidations during pagination
      // coalesce into one more frozen snapshot instead of interleaving pages.
      var reads = 0;
      do {
        _dirty = false;
        await _readSnapshot();
        reads++;
      } while (_dirty &&
          !_closed &&
          !_confirmationRecoveryRequired &&
          reads < 2);
      if (_closed || _transportClosed || _confirmationRecoveryRequired) {
        throw const OfflineDownloadsUnavailableException();
      }
      completion.complete();
    } catch (error, stack) {
      _unavailable();
      completion.completeError(error, stack);
    } finally {
      _refreshing = null;
      if (_dirty && !_closed && !_confirmationRecoveryRequired) {
        scheduleMicrotask(() {
          if (!_closed && !_confirmationRecoveryRequired) {
            unawaited(refresh().catchError((Object _) {}));
          }
        });
      }
    }
  }

  Future<void> _readSnapshot() async {
    final publicationGeneration = _publicationGeneration;
    String? snapshotId;
    try {
      // Retry idempotent pin cleanup before acquiring another bounded snapshot.
      for (final pending in _pendingReleases.toList()) {
        await _connection.releaseSnapshot(pending);
        _pendingReleases.remove(pending);
      }
      final first = await _connection.readPage();
      snapshotId = first.snapshotId;
      final identity = first.identity;
      _checkCatalogRevision(first.catalogRevision);
      if (snapshotId.isEmpty ||
          snapshotId.length > 128 ||
          identity.bootId.isEmpty ||
          identity.bootId.length > 128 ||
          identity.authorizationGeneration < 0 ||
          (!identity.accountScopeKnown && identity.accountId != null) ||
          (identity.accountId != null && !identity.hasAccountAuthority) ||
          first.revision < 0 ||
          first.totalEntries < 0 ||
          first.totalEntries > OfflineOwnerPage.maximumEntries ||
          first.storageCommittedBytes < 0 ||
          (first.storageQuotaBytes != null && first.storageQuotaBytes! <= 0) ||
          _retiredBoots.contains(identity.bootId)) {
        throw const OfflineOwnerProtocolException();
      }
      final current = _identity;
      if (current != null &&
          current.bootId == identity.bootId &&
          (first.revision < _revision ||
              identity.authorizationGeneration <
                  current.authorizationGeneration ||
              (!identity.matches(current) && first.revision <= _revision))) {
        throw const OfflineOwnerProtocolException();
      }
      final accountKey = (identity.bootId, identity.authorizationGeneration);
      if (identity.accountScopeKnown &&
          _confirmedAccounts.containsKey(accountKey) &&
          _confirmedAccounts[accountKey] != identity.accountId) {
        throw const OfflineOwnerProtocolException();
      }
      final entries = <OfflineDownload>[];
      final byId = <String, OfflineDownload>{};
      var page = first;
      while (true) {
        if (page.snapshotId != snapshotId ||
            !page.identity.matches(identity) ||
            page.revision != first.revision ||
            page.catalogRevision != first.catalogRevision ||
            page.totalEntries != first.totalEntries ||
            page.storageQuotaBytes != first.storageQuotaBytes ||
            page.storageCommittedBytes != first.storageCommittedBytes ||
            page.offset != entries.length ||
            page.entries.length > OfflineOwnerPage.pageSize ||
            entries.length + page.entries.length > first.totalEntries ||
            (page.entries.isEmpty && entries.length != first.totalEntries)) {
          throw const OfflineOwnerProtocolException();
        }
        for (final entry in page.entries) {
          if (entry.id.isEmpty || byId.containsKey(entry.id)) {
            throw const OfflineOwnerProtocolException();
          }
          entries.add(entry);
          byId[entry.id] = entry;
        }
        if (entries.length == first.totalEntries) break;
        page = await _connection.readPage(
          snapshotId: snapshotId,
          offset: entries.length,
        );
      }
      if (_closed ||
          _transportClosed ||
          publicationGeneration != _publicationGeneration) {
        throw const OfflineDownloadsUnavailableException();
      }
      final catalogRevision = first.catalogRevision;
      if (catalogRevision != null &&
          (_catalogRevision == null || catalogRevision > _catalogRevision!)) {
        await _reloadCatalog?.call(catalogRevision);
      }
      if (_closed ||
          _transportClosed ||
          publicationGeneration != _publicationGeneration) {
        throw const OfflineDownloadsUnavailableException();
      }
      // An ACK can arrive while this frozen snapshot's DB reload is pending.
      // Never publish a snapshot below that newly acknowledged commit.
      _checkCatalogRevision(catalogRevision);
      if (current != null && current.bootId != identity.bootId) {
        _retiredBoots.add(current.bootId);
        if (_retiredBoots.length > 32) {
          _retiredBoots.remove(_retiredBoots.first);
        }
      }
      // Publish only after every page is validated. Consumers never observe a
      // partial snapshot or a mixture of owner boots and account generations.
      _entries = List.unmodifiable(entries);
      _byId = Map.unmodifiable(byId);
      _identity = identity;
      if (identity.accountScopeKnown) {
        _confirmedAccounts[accountKey] = identity.accountId;
      }
      _confirmedAccounts.removeWhere(
        (key, _) =>
            key.$1 != identity.bootId ||
            key.$2 < identity.authorizationGeneration,
      );
      _revision = first.revision;
      _catalogRevision = catalogRevision;
      _quota = first.storageQuotaBytes;
      _committed = first.storageCommittedBytes;
      _state = OfflineConnectionState.ready;
      _error = null;
      notifyListeners();
    } finally {
      if (snapshotId != null) {
        // A failed release cannot turn an accepted durable command into a
        // replay. Detach also releases all pins at the host boundary.
        _pendingReleases.add(snapshotId);
        try {
          await _connection.releaseSnapshot(snapshotId);
          _pendingReleases.remove(snapshotId);
        } catch (_) {}
      }
    }
  }

  void _checkCatalogRevision(int? revision) {
    final minimum = _minimumCatalogRevision;
    final confirmed = _catalogRevision;
    if ((revision == null &&
            (_reloadCatalog != null || minimum != null || confirmed != null)) ||
        (revision != null &&
            (revision < 0 ||
                (minimum != null && revision < minimum) ||
                (confirmed != null && revision < confirmed)))) {
      throw const OfflineOwnerProtocolException();
    }
  }

  Future<Object?> _command(
    OfflineOwnerOperation operation, {
    String? entryId,
    Iterable<MusicTrack> tracks = const [],
    int? quota,
  }) {
    if (_closed ||
        _transportClosed ||
        _state != OfflineConnectionState.ready ||
        _identity == null) {
      return Future.error(const OfflineDownloadsUnavailableException());
    }
    // Capture authority now, not when an earlier long-running command drains.
    final identity = _identity!;
    final publicationGeneration = _publicationGeneration;
    void checkConfirmation() {
      if (publicationGeneration != _publicationGeneration ||
          _confirmationRecoveryRequired) {
        // Another concurrent command lost confirmation. An already-running
        // command is not a new explicit refresh and must not clear its fence.
        throw const OfflineOwnerCommandUnconfirmedException();
      }
    }

    final command = OfflineOwnerCommand(
      commandId: '$_clientId:${++_commandId}',
      identity: identity,
      operation: operation,
      entryId: entryId,
      tracks: tracks,
      storageQuotaBytes: quota,
    );
    return Future<Object?>.sync(() async {
      if (_closed ||
          _transportClosed ||
          _state != OfflineConnectionState.ready ||
          _identity == null ||
          !identity.matches(_identity!)) {
        throw const OfflineDownloadsUnavailableException();
      }
      OfflineOwnerReceipt receipt;
      try {
        receipt = await _connection.execute(command);
      } catch (_) {
        _unconfirmed();
        throw const OfflineOwnerCommandUnconfirmedException();
      }
      checkConfirmation();
      if (receipt.commandId != command.commandId ||
          !receipt.identity.matches(identity) ||
          receipt.revision < 0) {
        _unconfirmed();
        throw const OfflineOwnerCommandUnconfirmedException();
      }
      try {
        _checkCatalogRevision(receipt.catalogRevision);
      } catch (_) {
        _unconfirmed();
        throw const OfflineOwnerCommandUnconfirmedException();
      }
      if (receipt.catalogRevision != null) {
        _minimumCatalogRevision = receipt.catalogRevision;
      }
      // An event is not an acknowledgement. Force a read begun after the ACK,
      // joining/draining any earlier refresh before checking its minimum rev.
      final pending = _refreshing;
      if (pending != null) {
        try {
          await pending;
        } catch (_) {}
      }
      checkConfirmation();
      try {
        await refresh();
      } catch (_) {
        _unconfirmed();
        throw const OfflineOwnerCommandUnconfirmedException();
      }
      checkConfirmation();
      if (_identity == null ||
          !receipt.identity.matches(_identity!) ||
          _revision < receipt.revision ||
          (receipt.catalogRevision != null &&
              (_catalogRevision == null ||
                  _catalogRevision! < receipt.catalogRevision!))) {
        _unconfirmed();
        throw const OfflineOwnerCommandUnconfirmedException();
      }
      return receipt.value;
    });
  }

  @override
  Future<void> enqueue(MusicTrack track) async {
    await _command(OfflineOwnerOperation.enqueue, tracks: [track]);
  }

  @override
  Future<OfflineEnqueueBatchResult> enqueueBatch(
    Iterable<MusicTrack> tracks,
  ) async {
    final input = List<MusicTrack>.of(tracks);
    final value = await _command(
      OfflineOwnerOperation.enqueueBatch,
      tracks: input,
    );
    if (value is! OfflineEnqueueBatchResult ||
        value.accepted < 0 ||
        value.skipped < 0 ||
        value.failed < 0 ||
        value.total != input.length) {
      _unconfirmed();
      throw const OfflineOwnerCommandUnconfirmedException();
    }
    return value;
  }

  @override
  Future<void> pause(String id) async {
    await _command(OfflineOwnerOperation.pause, entryId: id);
  }

  @override
  Future<void> resume(String id) async {
    await _command(OfflineOwnerOperation.resume, entryId: id);
  }

  @override
  Future<void> cancel(String id) async {
    await _command(OfflineOwnerOperation.cancel, entryId: id);
  }

  @override
  Future<void> retry(String id) async {
    await _command(OfflineOwnerOperation.retry, entryId: id);
  }

  @override
  Future<void> remove(String id) async {
    await _command(OfflineOwnerOperation.remove, entryId: id);
  }

  @override
  Future<void> setStorageQuotaBytes(int? value) async {
    await _command(OfflineOwnerOperation.setQuota, quota: value);
  }

  @override
  Future<PlaybackSource?> resolveLocalSource(MusicTrack track) async {
    final expected = entryFor(track);
    final expectedUri = expected == null
        ? null
        : expected.mediaReference?.uri ?? File(expected.filePath).uri;
    final value = await _command(
      OfflineOwnerOperation.resolveLocalSource,
      tracks: [track],
    );
    if (value == null) return null;
    final current = entryFor(track);
    if (value is! PlaybackSource ||
        expected == null ||
        !expected.isComplete ||
        value.trackId != track.id ||
        !const {'file', 'content'}.contains(value.uri.scheme) ||
        value.uri != expectedUri ||
        current == null ||
        !current.isComplete ||
        current.contentSha1 != expected.contentSha1 ||
        current.receivedBytes != expected.receivedBytes ||
        (current.mediaReference?.uri ?? File(current.filePath).uri) !=
            expectedUri ||
        (value.uri.scheme == 'content' &&
            (expected.mediaReference == null || !value.uri.hasAuthority)) ||
        !value.uri.hasAbsolutePath ||
        value.uri.hasPort ||
        value.uri.hasQuery ||
        value.uri.hasFragment ||
        value.uri.userInfo.isNotEmpty ||
        value.headers.isNotEmpty) {
      _unconfirmed();
      throw const OfflineOwnerProtocolException();
    }
    return value;
  }

  @override
  bool canVerifyOfflineTarget(MusicTrack target) =>
      !_closed &&
      !_transportClosed &&
      _state == OfflineConnectionState.ready &&
      isCompletedOfflineTarget(target, entryFor(target));

  @override
  Future<OfflineContentObservation> verifyOfflineContent(
    MusicTrack selectedTarget, {
    required MediaContentFingerprint expected,
    bool Function()? isCancelled,
  }) async {
    if (!canVerifyOfflineTarget(selectedTarget)) {
      throw const MediaContentVerificationException(
        MediaContentVerificationFailure.invalidTarget,
      );
    }
    final connection = _connection;
    if (connection is! OfflineContentReader) {
      throw const MediaContentVerificationException(
        MediaContentVerificationFailure.unavailable,
      );
    }
    final settled = Completer<void>();
    _contentReads.add(settled.future);
    bool cancelled() =>
        _closed || _transportClosed || (isCancelled?.call() ?? false);
    try {
      if (cancelled()) {
        throw const MediaContentVerificationException(
          MediaContentVerificationFailure.cancelled,
        );
      }
      final observed = await (connection as OfflineContentReader)
          .verifyOfflineContent(
            selectedTarget,
            expected: expected,
            isCancelled: cancelled,
          );
      if (cancelled()) {
        throw const MediaContentVerificationException(
          MediaContentVerificationFailure.cancelled,
        );
      }
      if (observed.trackId != selectedTarget.id ||
          observed.fingerprint != expected) {
        throw const MediaContentVerificationException(
          MediaContentVerificationFailure.sourceChanged,
        );
      }
      return observed;
    } on MediaContentVerificationException {
      rethrow;
    } catch (_) {
      if (cancelled()) {
        throw const MediaContentVerificationException(
          MediaContentVerificationFailure.cancelled,
        );
      }
      throw const MediaContentVerificationException(
        MediaContentVerificationFailure.unavailable,
      );
    } finally {
      _contentReads.remove(settled.future);
      settled.complete();
    }
  }

  /// Detach is deliberately separate from dispose so the composition root can
  /// await platform subscription cleanup. It never cancels accepted downloads.
  Future<void> detach() {
    final pending = _detaching;
    if (pending != null) return pending;
    final completion = Completer<void>();
    _detaching = completion.future;
    _closed = true;
    _state = OfflineConnectionState.closed;
    _error = null;
    notifyListeners();
    unawaited(() async {
      try {
        try {
          await _subscription.cancel();
          await Future.wait(_contentReads.toList());
        } finally {
          await _connection.detach();
        }
        _pendingReleases.clear();
        completion.complete();
      } catch (error, stack) {
        completion.completeError(error, stack);
      }
    }());
    return completion.future;
  }

  @override
  void dispose() {
    unawaited(detach().catchError((Object _) {}));
    super.dispose();
  }
}
