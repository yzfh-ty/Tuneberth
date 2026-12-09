import '../../library/domain/music_track.dart';
import 'offline_download.dart';

/// A process owner identity, separate from rotating access tokens. The native
/// host must supply its durable authorization generation before admitting work.
final class OfflineOwnerIdentity {
  const OfflineOwnerIdentity({
    required this.bootId,
    required this.authorizationGeneration,
    required this.accountId,
    this.accountScopeKnown = true,
  });

  final String bootId;
  final int authorizationGeneration;
  final String? accountId;

  /// False means the Owner has not confirmed this authorization's account.
  /// A known null account is an acknowledged absence, not a pending profile.
  final bool accountScopeKnown;
  bool get hasAccountAuthority =>
      accountScopeKnown &&
      authorizationGeneration > 0 &&
      (accountId?.isNotEmpty ?? false);

  bool matches(OfflineOwnerIdentity other) =>
      bootId == other.bootId &&
      authorizationGeneration == other.authorizationGeneration &&
      accountId == other.accountId &&
      accountScopeKnown == other.accountScopeKnown;
}

/// Every page belongs to one frozen snapshot. Live progress cannot change the
/// contents of later pages while a connection is reading them.
final class OfflineOwnerPage {
  OfflineOwnerPage({
    required this.snapshotId,
    required this.identity,
    required this.revision,
    this.catalogRevision,
    required this.offset,
    required this.totalEntries,
    required Iterable<OfflineDownload> entries,
    required this.storageQuotaBytes,
    required this.storageCommittedBytes,
  }) : entries = List.unmodifiable(entries);

  static const maximumEntries = 20000;
  static const pageSize = 128;

  final String snapshotId;
  final OfflineOwnerIdentity identity;
  final int revision;

  /// Durable SQLite catalog revision, independent from live download progress.
  /// Null means this connection does not provide a catalog acknowledgement.
  final int? catalogRevision;
  final int offset;
  final int totalEntries;
  final List<OfflineDownload> entries;
  final int? storageQuotaBytes;
  final int storageCommittedBytes;
}

enum OfflineOwnerOperation {
  enqueue,
  enqueueBatch,
  pause,
  resume,
  cancel,
  retry,
  remove,
  setQuota,
  resolveLocalSource,
}

/// Commands carry the authority visible when the user acted. A new account or
/// owner boot must reject a delayed request rather than applying it elsewhere.
final class OfflineOwnerCommand {
  OfflineOwnerCommand({
    required this.commandId,
    required this.identity,
    required this.operation,
    this.entryId,
    Iterable<MusicTrack> tracks = const [],
    this.storageQuotaBytes,
  }) : tracks = List.unmodifiable(tracks);

  final String commandId;
  final OfflineOwnerIdentity identity;
  final OfflineOwnerOperation operation;
  final String? entryId;
  final List<MusicTrack> tracks;
  final int? storageQuotaBytes;
}

final class OfflineOwnerReceipt {
  const OfflineOwnerReceipt({
    required this.commandId,
    required this.identity,
    required this.revision,
    this.catalogRevision,
    this.value,
  });

  final String commandId;
  final OfflineOwnerIdentity identity;
  final int revision;
  final int? catalogRevision;
  final Object? value;
}

/// This connection owns subscriptions and pinned snapshots, never the manager,
/// HTTP clients, credentials, database, scheduler or execution permit.
abstract interface class OfflineOwnerConnection {
  Stream<void> get invalidations;
  Future<OfflineOwnerPage> readPage({String? snapshotId, int offset = 0});
  Future<void> releaseSnapshot(String snapshotId);
  Future<OfflineOwnerReceipt> execute(OfflineOwnerCommand command);
  Future<void> detach();
}

final class OfflineOwnerProtocolException implements Exception {
  const OfflineOwnerProtocolException();

  @override
  String toString() => '离线下载连接需要重新同步';
}

/// A lost reply must not trigger an automatic replay of a mutating command.
/// A refreshed projection lets the user inspect the authoritative result.
final class OfflineOwnerCommandUnconfirmedException implements Exception {
  const OfflineOwnerCommandUnconfirmedException();

  @override
  String toString() => '未能确认下载操作的结果，请刷新后检查';
}
