import '../../library/domain/music_track.dart';
import 'offline_promotion.dart';
import 'offline_media_store.dart';

enum OfflineDownloadStatus {
  queued,
  downloading,
  verifying,
  paused,
  completed,
  cancelled,
  failed,
}

/// What the user asked for, independent from a worker's current state. A
/// failed/completed transfer can retain running intent without being eligible
/// for another automatic attempt; the scheduler also checks execution status.
enum OfflineDownloadIntent { running, paused, cancelled }

/// Counts each input once. Accepted jobs are durable, or verified copies whose
/// catalog repair completed; the network transfer itself may still fail later.
final class OfflineEnqueueBatchResult {
  const OfflineEnqueueBatchResult({
    required this.accepted,
    required this.skipped,
    required this.failed,
  });

  final int accepted;
  final int skipped;
  final int failed;

  int get total => accepted + skipped + failed;
}

/// A device-owned copy, with an account/file-version scoped identity.
///
/// [track] contains display metadata and the original cloud identity. Signed
/// playback URLs and authorization headers are never part of this model.
final class OfflineDownload {
  const OfflineDownload({
    required this.id,
    required this.accountId,
    required this.track,
    required this.status,
    required this.filePath,
    this.receivedBytes = 0,
    this.totalBytes = 0,
    this.errorMessage,
    this.contentSha1 = '',
    this.promotion,
    this.mediaReference,
    this.retainedMediaPromotions = const [],
    this.systemInterrupted = false,
    this.authorizationGeneration,
    this._intent,
    this.intentRevision = 0,
    this.queueOrdinal = 0,
    this.executionAttempt = 0,
  }) : assert(
         authorizationGeneration == null ||
             (authorizationGeneration > 0 &&
                 authorizationGeneration <= maximumAuthorizationGeneration),
       );

  static const maximumAuthorizationGeneration = 9007199254740991;

  final String id;
  final String accountId;

  final OfflineDownloadIntent? _intent;
  OfflineDownloadIntent get intent =>
      _intent ??
      switch (status) {
        OfflineDownloadStatus.paused => OfflineDownloadIntent.paused,
        OfflineDownloadStatus.cancelled => OfflineDownloadIntent.cancelled,
        _ => OfflineDownloadIntent.running,
      };

  /// Globally increasing user command identity. Zero denotes a legacy record
  /// which cannot authorize automatic recovery or a notification action.
  final int intentRevision;

  /// Durable FIFO position, renewed only by an explicit admission/retry/resume.
  final int queueOrdinal;

  /// A durable execution fence, flushed before a worker starts. Explicit local
  /// recovery may inspect a body first, but fences rename/publication too.
  final int executionAttempt;

  /// Durable authorization that admitted this task, independent from token
  /// rotation and from its stable account/file-version content identity.
  /// Legacy records have no generation and cannot authorize automatic work.
  /// Completed device-owned copies remain usable without account authority.
  final int? authorizationGeneration;
  final MusicTrack track;
  final OfflineDownloadStatus status;
  final String filePath;
  final int receivedBytes;
  final int totalBytes;
  final String? errorMessage;
  final String contentSha1;
  final OfflinePromotion? promotion;
  final OfflineMediaReference? mediaReference;
  final List<OfflinePromotion> retainedMediaPromotions;

  /// Running user intent retained while a system execution permit is absent.
  /// This never authorizes a transfer by itself; the host must grant a fresh
  /// account/session/authorization-scoped permit before execution.
  final bool systemInterrupted;

  bool get isComplete => status == OfflineDownloadStatus.completed;
  bool get isPaused => status == OfflineDownloadStatus.paused;
  bool get isActive => switch (status) {
    OfflineDownloadStatus.queued ||
    OfflineDownloadStatus.downloading ||
    OfflineDownloadStatus.verifying => true,
    _ => false,
  };

  double? get progress =>
      totalBytes <= 0 ? null : (receivedBytes / totalBytes).clamp(0.0, 1.0);

  MusicTrack get localTrack => track.copyWith(
    id: 'offline:$id',
    sourceType: MusicSourceType.offline,
    filePath: mediaReference?.uri.toString() ?? filePath,
    fileSize: isComplete ? receivedBytes : track.fileSize,
    sha1: contentSha1.isEmpty ? track.sha1 : contentSha1,
    pickCode: '',
    parentId: '',
    clearArtwork: true,
  );

  OfflineDownload copyWith({
    OfflineDownloadStatus? status,
    int? receivedBytes,
    int? totalBytes,
    String? errorMessage,
    bool clearError = false,
    String? contentSha1,
    OfflinePromotion? promotion,
    bool clearPromotion = false,
    OfflineMediaReference? mediaReference,
    bool clearMediaReference = false,
    List<OfflinePromotion>? retainedMediaPromotions,
    bool? systemInterrupted,
    int? authorizationGeneration,
    bool clearAuthorizationGeneration = false,
    OfflineDownloadIntent? intent,
    int? intentRevision,
    int? queueOrdinal,
    int? executionAttempt,
  }) => OfflineDownload(
    id: id,
    accountId: accountId,
    intent: intent ?? this.intent,
    intentRevision: intentRevision ?? this.intentRevision,
    queueOrdinal: queueOrdinal ?? this.queueOrdinal,
    executionAttempt: executionAttempt ?? this.executionAttempt,
    authorizationGeneration: clearAuthorizationGeneration
        ? null
        : (authorizationGeneration ?? this.authorizationGeneration),
    track: track,
    status: status ?? this.status,
    filePath: filePath,
    receivedBytes: receivedBytes ?? this.receivedBytes,
    totalBytes: totalBytes ?? this.totalBytes,
    errorMessage: clearError ? null : (errorMessage ?? this.errorMessage),
    contentSha1: contentSha1 ?? this.contentSha1,
    promotion: clearPromotion ? null : (promotion ?? this.promotion),
    mediaReference: clearMediaReference
        ? null
        : (mediaReference ?? this.mediaReference),
    retainedMediaPromotions:
        retainedMediaPromotions ?? this.retainedMediaPromotions,
    systemInterrupted:
        systemInterrupted ??
        (status == null || status == OfflineDownloadStatus.queued
            ? this.systemInterrupted
            : false),
  );
}
