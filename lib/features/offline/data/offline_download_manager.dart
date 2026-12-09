import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;

import '../../library/data/local_content_hasher.dart';
import '../../library/data/local_media_content_verifier.dart';
import '../../library/domain/media_content_verification.dart';
import '../../library/domain/music_track.dart';
import '../../playback/domain/playback_source.dart';
import '../domain/offline_download.dart';
import '../domain/offline_downloads.dart';
import '../domain/offline_content_verification.dart';
import '../domain/offline_promotion.dart';
import '../domain/offline_schedule_outbox.dart';
import 'offline_directory_lease.dart';
import 'offline_partial_file.dart';
import 'offline_media_store.dart';

part 'offline_download_media_store.dart';
part 'android_offline_media_migration.dart';
part 'offline_download_content_verification.dart';

/// Serial, bounded-memory downloads into an application-owned directory.
///
/// Only verified, atomically promoted files are exposed to playback. Completed
/// copies belong to this device and remain explicitly accessible after logout;
/// a cloud queue can reuse them only for the same verified account and version.
class OfflineDownloadManager extends ChangeNotifier
    implements
        OfflineDownloads,
        OfflineScheduleStore,
        OfflineContentVerificationSource {
  OfflineDownloadManager({
    required this._directory,
    required this._resolveSource,
    required this._accountId,
    required this._sessionEpoch,
    this._authorizationGeneration,
    http.Client Function()? clientFactory,
    this._onCompletedTracksChanged,
    this.networkTimeout = const Duration(seconds: 30),
    int? storageQuotaBytes,
    this._saveStorageQuota,
    OfflineDirectoryLease? directoryLease,
    this.requireCatalogSync = false,
    this._executionPermitted = true,
    this.mediaStores,
  }) : _clientFactory = clientFactory ?? http.Client.new,
       _providedDirectoryLease = directoryLease,
       _storageQuotaBytes = _validateQuota(storageQuotaBytes);

  final Directory _directory;
  final Future<PlaybackSource> Function(MusicTrack, bool) _resolveSource;
  final String? Function() _accountId;
  final int Function() _sessionEpoch;

  /// Omit only for stores without durable authorization support. A supplied
  /// callback returning null means the authority is not ready, never desktop
  /// compatibility or generation zero.
  final int? Function()? _authorizationGeneration;
  final http.Client Function() _clientFactory;
  final Future<void> Function(List<MusicTrack>)? _onCompletedTracksChanged;
  final Future<void> Function(int?)? _saveStorageQuota;
  final Duration networkTimeout;
  final bool requireCatalogSync;
  final OfflineMediaStoreRouter? mediaStores;
  final _entries = <String, OfflineDownload>{};
  final _pendingAdmissions = <String, _BatchAdmission>{};
  int _intentCounter = 0;
  int _executionCounter = 0;
  int _scheduleRevision = 0;
  int _scheduleAcknowledgedRevision = 0;
  String? _scheduleKey;
  OfflineScheduleSnapshot? _committedSchedule;
  int _committedScheduleAcknowledgement = 0;
  final _deliveredScheduleRevisions = <int>{};
  final _pendingCompleteIds = <String>{};
  final _deviceRepairIds = <String>{};
  final _retryRequests = <String, int>{};
  final _queue = Queue<String>();
  Future<void>? _initializing;
  Future<void>? _worker;
  Future<void> _persistence = Future.value();
  Future<void> _catalog = Future.value();
  Future<void> _admissionOperations = Future.value();
  Future<void> _completionOperations = Future.value();
  Future<void> _storageOperations = Future.value();
  Future<void> _pauseOperations = Future.value();
  Future<void> _systemOperations = Future.value();
  Future<void>? _foregroundResuming;
  _ForegroundExecutionRequest? _foregroundResumeRequest;
  Future<void>? _maintenanceDrain;
  final _sourceResolutions = <Future<void>>{};
  final _offlineReadOwners = Set<MediaContentVerifier>.identity();
  bool _executionPermitted;
  bool _mediaMigrationBlocked = false;
  int _mediaMigrationReservedBytes = 0;
  int _mediaManifestReservedBytes = 0;
  bool get mediaMigrationBlocked => _mediaMigrationBlocked;
  int _executionGeneration = 0;
  int _executionHostGeneration = 0;
  final _pauseGenerations = <String, int>{};
  final _ownedMediaBytes = <String, int>{};
  int? _storageQuotaBytes;
  Future<void>? _closing;
  _DownloadRun? _active;
  bool _closed = false;
  final OfflineDirectoryLease? _providedDirectoryLease;
  OfflineDirectoryLease? _directoryLease;
  bool _lockHeld = false;
  OfflineConnectionState _connectionState = OfflineConnectionState.initializing;
  String? _errorMessage;

  @override
  OfflineConnectionState get connectionState => _connectionState;

  @override
  String? get errorMessage => _errorMessage;

  /// A host execution permission, independent from each task's user intent.
  /// Closing a UI connection must not change this permission.
  bool get executionPermitted => _hasExecutionPermit;

  /// A completed manifest candidate is not committed to the playable catalog
  /// until its publication operation has drained. Hosts must retain ownership
  /// through this boundary even if the candidate no longer looks active.
  bool get hasPendingCatalogPublication => _pendingCompleteIds.isNotEmpty;

  _ResumeSession? _executionPermitSession;
  Map<String, OfflineScheduleTarget>? _executionPermitTargets;
  bool get _hasExecutionPermit =>
      _executionPermitted &&
      !_mediaMigrationBlocked &&
      (_executionPermitSession == null ||
          _matchesResumeSession(_executionPermitSession!));

  bool _hasEntryExecutionPermit(OfflineDownload entry) {
    if (!_hasExecutionPermit) return false;
    final targets = _executionPermitTargets;
    if (targets == null) return true;
    final target = targets[entry.id];
    return target != null &&
        target.intentRevision == entry.intentRevision &&
        target.queueOrdinal == entry.queueOrdinal &&
        target.accountId == entry.accountId &&
        target.authorizationGeneration == entry.authorizationGeneration;
  }

  // Direct user retries create a new intent identity. A scoped system host
  // cannot lend its old identity to their rename/catalog fast paths; admit
  // them first and let a fresh host recover their existing bytes in the worker.
  bool get _allowsDirectRecovery =>
      _hasExecutionPermit && _executionPermitTargets == null;

  @override
  int? get storageQuotaBytes => _storageQuotaBytes;

  /// Audio bytes on disk plus all accepted jobs' remaining size commitments.
  /// Manifest/checkpoint bookkeeping is not part of the audio storage quota.
  @override
  int get storageCommittedBytes => _committedBytes(_entries.values);

  static int? _validateQuota(int? value) {
    if (value != null && value <= 0) {
      throw ArgumentError('离线存储配额必须为正整数');
    }
    return value;
  }

  Future<T> _serializeStorage<T>(Future<T> Function() action) {
    final operation = _storageOperations.then((_) async {
      await _closeOfflineReadOwners();
      return action();
    });
    _storageOperations = operation.then<void>((_) {}, onError: (Object _) {});
    return operation;
  }

  Future<void> _scanStorage() async {
    final found = <String, int>{};
    await for (final entity in _directory.list(followLinks: false)) {
      if (entity is File &&
          RegExp(
            r'^[a-f0-9]{64}\.(?:[a-z0-9]{1,8}(?:\.part)?|migration-[a-f0-9]{32}\.part)$',
          ).hasMatch(p.basename(entity.path))) {
        found[entity.path] = await entity.length();
      }
    }
    _ownedMediaBytes
      ..clear()
      ..addAll(found);
  }

  int _committedBytes(Iterable<OfflineDownload> entries) {
    var committed =
        _ownedMediaBytes.values.fold(0, (sum, bytes) => sum + bytes) +
        _externalMediaBytes(entries) +
        _mediaMigrationReservedBytes;
    for (final entry in entries) {
      committed += _reservedBytes(entry);
    }
    return committed;
  }

  int _reservedBytes(OfflineDownload? entry) {
    if (entry == null || !entry.isActive) return 0;
    // Promotion moves these bytes from the partial to the final path before
    // the catalog/manifest publish can finish. They already exist on disk, so
    // this run no longer needs a remaining-size reservation.
    if (_active?.id == entry.id && _active!.storagePromoted) return 0;
    final expected = entry.track.fileSize > 0
        ? entry.track.fileSize
        : entry.totalBytes;
    final partial = _ownedMediaBytes['${entry.filePath}.part'] ?? 0;
    final external =
        usesExternalMediaStore && entry.promotion?.mediaPublication == null
        ? max(expected, partial)
        : 0;
    return (expected > partial ? expected - partial : 0) + external;
  }

  void _checkStorageBudget(int committed) {
    final quota = _storageQuotaBytes;
    if (quota != null && committed > quota) {
      throw StateError(_quotaExceededMessage);
    }
  }

  @override
  Future<void> setStorageQuotaBytes(
    int? value, {
    Future<void> Function(int?)? persist,
  }) {
    _validateQuota(value);
    return _serializeAdmission(() async {
      await initialize();
      _checkOpen();
      await _serializeStorage(() async {
        await _scanStorage();
        _checkOpen();
        if (value != null && value < storageCommittedBytes) {
          throw StateError('离线存储配额不能低于已占用和已预留的空间');
        }
        // Holding both gates prevents a writer or admission from crossing a
        // smaller quota while its durable preference acknowledgement is pending.
        await (persist ?? _saveStorageQuota)?.call(value);
        _checkOpen();
        _storageQuotaBytes = value;
        _notify();
      });
    });
  }

  OfflineDownload _publicEntry(OfflineDownload entry) =>
      entry.isComplete && _pendingCompleteIds.contains(entry.id)
      ? entry.copyWith(status: OfflineDownloadStatus.verifying)
      : entry;

  @override
  List<OfflineDownload> get entries =>
      List.unmodifiable(_entries.values.map(_publicEntry));
  List<MusicTrack> get completedTracks => [
    for (final entry in _entries.values)
      if (entry.isComplete && !_pendingCompleteIds.contains(entry.id))
        entry.localTrack,
  ];
  int get completedBytes => _entries.values
      .where(
        (entry) => entry.isComplete && !_pendingCompleteIds.contains(entry.id),
      )
      .fold(0, (total, entry) => total + entry.receivedBytes);
  bool get hasActiveDownloads =>
      _pendingCompleteIds.isNotEmpty ||
      _entries.values.any((entry) => entry.isActive);

  File get _manifest => File(p.join(_directory.path, 'manifest.json'));

  static final _cacheIdPattern = RegExp(r'^[a-f0-9]{64}$');
  static final _sha1Pattern = RegExp(r'^[a-fA-F0-9]{40}$');
  static final _extensionPattern = RegExp(r'^[a-z0-9]{1,8}$');
  static const _maximumManifestBytes = 16 * 1024 * 1024;
  static const _maximumEntries = 20000;
  static const _maximumDownloadBytes = 16 * 1024 * 1024 * 1024;
  static const _quotaExceededMessage = '离线存储配额不足，请清理文件或提高配额后重试';

  int _nextIntentRevision() {
    if (_intentCounter >= OfflineDownload.maximumAuthorizationGeneration) {
      throw StateError('下载任务版本已达上限，请备份后重建离线目录');
    }
    return ++_intentCounter;
  }

  OfflineDownload _withRunningIntent(OfflineDownload entry) {
    final revision = _nextIntentRevision();
    return entry.copyWith(
      intent: OfflineDownloadIntent.running,
      intentRevision: revision,
      queueOrdinal: revision,
      executionAttempt: 0,
    );
  }

  int _nextExecutionAttempt() {
    if (_executionCounter >= OfflineDownload.maximumAuthorizationGeneration) {
      throw StateError('下载执行版本已达上限，请备份后重建离线目录');
    }
    return ++_executionCounter;
  }

  bool _scheduleEligible(OfflineDownload entry) =>
      entry.intent == OfflineDownloadIntent.running &&
      entry.intentRevision > 0 &&
      entry.queueOrdinal > 0 &&
      entry.isActive;

  OfflineScheduleSnapshot _scheduleSnapshot(
    Iterable<OfflineDownload> records,
    int revision,
  ) => OfflineScheduleSnapshot(
    revision: revision,
    targets: [
      for (final entry in records)
        if (_scheduleEligible(entry))
          OfflineScheduleTarget(
            entryId: entry.id,
            intentRevision: entry.intentRevision,
            queueOrdinal: entry.queueOrdinal,
            accountId: entry.accountId,
            authorizationGeneration: entry.authorizationGeneration,
          ),
    ],
  );

  String _schedulingKey(Iterable<OfflineDownload> records) {
    final ordered = records.toList()..sort((a, b) => a.id.compareTo(b.id));
    return jsonEncode([
      for (final entry in ordered)
        [
          entry.id,
          entry.intent.name,
          entry.intentRevision,
          entry.queueOrdinal,
          entry.accountId,
          entry.authorizationGeneration,
          _scheduleEligible(entry),
        ],
    ]);
  }

  /// Reads the last renamed manifest's projection even after its outbox ACK.
  /// In-memory admission or a failed write can never become a system job.
  Future<OfflineScheduleSnapshot> readCurrentSchedule() async {
    await initialize();
    _checkOpen();
    await _waitForCommittedSchedule();
    _checkOpen();
    final snapshot = _committedSchedule;
    if (snapshot == null) throw StateError('下载调度快照尚未提交');
    return snapshot;
  }

  /// Returns an unacknowledged successfully committed scheduling projection.
  @override
  Future<OfflineScheduleSnapshot?> readPendingSchedule() async {
    await initialize();
    _checkOpen();
    await _waitForCommittedSchedule();
    _checkOpen();
    final snapshot = _committedSchedule;
    if (snapshot == null ||
        snapshot.revision <= _committedScheduleAcknowledgement) {
      return null;
    }
    _deliveredScheduleRevisions.add(snapshot.revision);
    if (_deliveredScheduleRevisions.length > 32) {
      _deliveredScheduleRevisions.remove(_deliveredScheduleRevisions.first);
    }
    return snapshot;
  }

  Future<void> _waitForCommittedSchedule() async {
    while (true) {
      final completion = _completionOperations;
      final persistence = _persistence;
      // Completion writes its candidate before catalog publication. Exposing
      // that temporary empty schedule could make JobScheduler stop the very
      // host still committing it. Await the actual publication/rollback and
      // every persistence tail it appends, including a concurrent admission.
      await completion.catchError((Object _) {});
      await persistence.catchError((Object _) {});
      if (identical(completion, _completionOperations) &&
          identical(persistence, _persistence)) {
        return;
      }
    }
  }

  @override
  Future<void> acknowledgeSchedule(int revision) async {
    await initialize();
    _checkOpen();
    if (revision > 0 && revision <= _committedScheduleAcknowledgement) return;
    if (revision <= 0 ||
        revision > (_committedSchedule?.revision ?? 0) ||
        !_deliveredScheduleRevisions.contains(revision)) {
      throw StateError('下载调度确认已失效，请重新同步');
    }
    await _persist(acknowledgeSchedule: revision);
    _deliveredScheduleRevisions.removeWhere((value) => value <= revision);
  }

  /// The native host must also hold a fresh execution permit. This fence only
  /// rejects stale jobs/actions, including delete/re-add of the same cache ID.
  bool acceptsScheduledTarget(OfflineScheduleTarget target) {
    final entry = _entries[target.entryId];
    if (_closed || entry == null || !_scheduleEligible(entry)) return false;
    final committed = _committedSchedule;
    return committed != null &&
        committed.targets.any((value) => value.matches(target)) &&
        target.intentRevision == entry.intentRevision &&
        target.queueOrdinal == entry.queueOrdinal &&
        target.accountId == entry.accountId &&
        target.authorizationGeneration == entry.authorizationGeneration;
  }

  static String _promotionAttempt() {
    final random = Random.secure();
    return List.generate(
      16,
      (_) => random.nextInt(256),
    ).map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();
  }

  String _identity(MusicTrack track, String account) => sha256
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

  String _filePath(String id, MusicTrack track) {
    final raw = track.extension.toLowerCase();
    final extension = _extensionPattern.hasMatch(raw) ? raw : 'audio';
    return p.join(_directory.path, '$id.$extension');
  }

  OfflinePartialFile _partial(OfflineDownload entry) => OfflinePartialFile(
    part: File('${entry.filePath}.part'),
    identity: entry.id,
    expectedSize: entry.track.fileSize,
    hasExpectedSha1: _sha1Pattern.hasMatch(entry.track.sha1.trim()),
    maximumBytes: _maximumDownloadBytes,
  );

  @override
  OfflineDownload? entryFor(MusicTrack track) {
    if (track.isOffline) {
      final entry = _entries[track.id.replaceFirst('offline:', '')];
      return entry == null ? null : _publicEntry(entry);
    }
    final account = _accountId();
    if (!track.isCloud || account == null || account.isEmpty) return null;
    final entry = _entries[_identity(track, account)];
    return entry == null ? null : _publicEntry(entry);
  }

  @override
  bool canVerifyOfflineTarget(MusicTrack target) =>
      !_closed &&
      !_mediaMigrationBlocked &&
      isCompletedOfflineTarget(target, entryFor(target)) &&
      !_pendingCompleteIds.contains(target.id.replaceFirst('offline:', ''));

  @override
  Future<OfflineContentObservation> verifyOfflineContent(
    MusicTrack selectedTarget, {
    required MediaContentFingerprint expected,
    bool Function()? isCancelled,
  }) => _verifyOfflineContent(selectedTarget, expected, isCancelled);

  Future<void> initialize() {
    _checkOpen();
    final existing = _initializing;
    if (existing != null) return existing;
    // Install the shared future before any notification can reenter initialize
    // or close. A failed initialization remains cached and never acquires a
    // second directory owner behind an unavailable UI projection.
    final completion = Completer<void>();
    _initializing = completion.future;
    unawaited(_finishInitialization(completion));
    return completion.future;
  }

  Future<void> _finishInitialization(Completer<void> completion) async {
    try {
      await _initialize();
      if (!_closed) {
        _connectionState = OfflineConnectionState.ready;
        _errorMessage = null;
        _notify();
      }
      completion.complete();
    } catch (error, stackTrace) {
      if (!_closed) {
        _connectionState = OfflineConnectionState.unavailable;
        _errorMessage = '离线存储暂不可用，请稍后重试';
        _notify();
      }
      completion.completeError(error, stackTrace);
    }
  }

  Future<void> _initialize() async {
    try {
      final provided = _providedDirectoryLease;
      if (provided != null) {
        final canonical = await _directory.resolveSymbolicLinks();
        if (provided.isReleased ||
            !p.equals(canonical, provided.canonicalPath)) {
          throw StateError('离线目录租约不匹配');
        }
        _directoryLease = provided;
      } else {
        await _directory.create(recursive: true);
        // App-private Android locations can themselves be platform aliases.
        // Resolve them before joining the shared lock registry. User-selected
        // migration targets have the coordinator's stricter component check.
        final canonical = await _directory.resolveSymbolicLinks();
        _directoryLease = await OfflineDirectoryLease.acquire(
          Directory(canonical),
        );
      }
      _lockHeld = true;
    } catch (_) {
      await _releaseDirectoryLock();
      throw StateError('另一个 Tuneberth 实例正在使用离线目录，或目录不可写');
    }
    try {
      await _initializeOwned();
    } catch (_) {
      await _releaseDirectoryLock();
      rethrow;
    }
  }

  Future<void> _initializeOwned() async {
    if (await _manifest.exists()) {
      try {
        if (await _manifest.length() > _maximumManifestBytes) {
          throw const FormatException('Offline index is too large');
        }
        final decoded = jsonDecode(await _manifest.readAsString());
        if (decoded is Map &&
            decoded['version'] is int &&
            (decoded['version'] == 1 ||
                decoded['version'] == 2 ||
                decoded['version'] == 3)) {
          final legacy = decoded['version'] == 1;
          if (!legacy) {
            int counter(String key) {
              final value = decoded[key];
              if (value is! int ||
                  value < 0 ||
                  value > OfflineDownload.maximumAuthorizationGeneration) {
                throw const FormatException('Invalid offline counter');
              }
              return value;
            }

            _intentCounter = counter('intentCounter');
            _executionCounter = counter('executionCounter');
            _scheduleRevision = counter('scheduleRevision');
            _scheduleAcknowledgedRevision = counter(
              'scheduleAcknowledgedRevision',
            );
            if (_scheduleRevision == 0 ||
                _scheduleAcknowledgedRevision > _scheduleRevision) {
              throw const FormatException('Invalid scheduling revision');
            }
          }
          final records = decoded['entries'];
          if (records is List) {
            if (records.length > _maximumEntries) {
              throw const FormatException('Too many offline entries');
            }
            final decodedEntries = <OfflineDownload>[];
            final identities = <String>{};
            final intentRevisions = <int>{};
            final queueOrdinals = <int>{};
            for (final raw in records) {
              final entry = _decodeEntry(
                raw,
                legacy: legacy,
                mediaAllowed: decoded['version'] == 3,
              );
              if (entry == null ||
                  !identities.add(entry.id) ||
                  (!legacy &&
                      (entry.intentRevision > _intentCounter ||
                          entry.queueOrdinal > _intentCounter ||
                          entry.executionAttempt > _executionCounter ||
                          (entry.intentRevision > 0 &&
                              !intentRevisions.add(entry.intentRevision)) ||
                          (entry.queueOrdinal > 0 &&
                              !queueOrdinals.add(entry.queueOrdinal))))) {
                throw const FormatException('Invalid offline entry');
              }
              decodedEntries.add(entry);
            }
            if (!legacy) {
              _scheduleKey = _schedulingKey(decodedEntries);
              _committedSchedule = _scheduleSnapshot(
                decodedEntries,
                _scheduleRevision,
              );
              _committedScheduleAcknowledgement = _scheduleAcknowledgedRevision;
            }
            // Validate the whole snapshot before even inspecting/discarding
            // partials: an invalid later record invalidates the entire index.
            for (final entry in decodedEntries) {
              var restored = entry;
              if (entry.isComplete && entry.mediaReference == null) {
                final file = File(entry.filePath);
                var unavailable = !_sha1Pattern.hasMatch(entry.contentSha1);
                try {
                  unavailable =
                      unavailable || await file.length() != entry.receivedBytes;
                } on FileSystemException catch (error) {
                  if (_isMissingFileError(error)) unavailable = true;
                }
                if (unavailable) {
                  restored = entry.copyWith(
                    status: OfflineDownloadStatus.failed,
                    errorMessage: '离线文件缺失或大小已改变，请重新下载',
                  );
                }
              } else if (entry.isActive) {
                if (!legacy &&
                    entry.intentRevision > 0 &&
                    (!_executionPermitted || entry.systemInterrupted)) {
                  // A cold system host may recover an unannounced process
                  // death. Recovery preserves running intent, never authority
                  // to execute before a fresh host/account permit arrives.
                  _executionPermitted = false;
                  restored = entry.copyWith(
                    status: OfflineDownloadStatus.queued,
                    systemInterrupted: true,
                    clearError: true,
                  );
                } else {
                  restored = entry.copyWith(
                    status: OfflineDownloadStatus.failed,
                    systemInterrupted: false,
                    errorMessage: '上次下载未完成，请重试',
                  );
                }
              }
              if (!restored.isComplete) {
                final prepared = restored.promotion;
                final preparedBody = prepared == null
                    ? null
                    : await _verifiedPromotionBody(restored);
                if (preparedBody != null) {
                  // A prepared body is not yet a device-owned completed copy.
                  // Keep user intent and require an explicit same-account retry.
                  restored = restored.copyWith(
                    receivedBytes: prepared!.size,
                    totalBytes: prepared.size,
                  );
                } else if (prepared?.mediaPublication == null) {
                  restored = restored.copyWith(clearPromotion: true);
                  final partial = _partial(restored);
                  final progress = await partial.inspectProgress();
                  if (progress > 0 ||
                      !_sha1Pattern.hasMatch(restored.contentSha1)) {
                    restored = restored.copyWith(receivedBytes: progress);
                  }
                  if (progress == 0) await partial.discard();
                }
              }
              _entries[entry.id] = restored;
            }
          } else {
            throw const FormatException('Invalid offline entries');
          }
        } else {
          throw const FormatException('Invalid offline index');
        }
      } on FormatException {
        // A corrupt index must never turn an unverified file into a playable one.
        // Preserve it for recovery instead of silently overwriting the index.
        await _manifest.copy(
          p.join(
            _directory.path,
            'manifest.corrupt.${DateTime.now().microsecondsSinceEpoch}.json',
          ),
        );
        // An incomplete snapshot would cascade-delete favorites, playlists
        // and history. Keep the original bytes and catalog for recovery.
        throw StateError('离线索引损坏，已保留原始数据，请恢复索引后重试');
      }
    }
    // Preserve only indexed, checkpointed partials; unrelated user files stay.
    final kept = <String>{
      for (final entry in _entries.values)
        if (!entry.isComplete && entry.receivedBytes > 0)
          '${entry.filePath}.part',
    };
    await for (final entity in _directory.list(followLinks: false)) {
      final name = p.basename(entity.path);
      if (entity is File &&
          RegExp(
            r'^[a-f0-9]{64}\.[a-z0-9]{1,8}\.part(?:\.resume\.json(?:\.tmp)?)?$',
          ).hasMatch(name)) {
        final base = entity.path.replaceFirst(
          RegExp(r'\.resume\.json(?:\.tmp)?$'),
          '',
        );
        if (!kept.contains(base) || name.endsWith('.tmp')) {
          await _deleteIfPresent(entity);
        }
      }
    }
    await _scanStorage();
    await _persist();
    try {
      await _syncCatalog();
    } catch (_) {
      if (requireCatalogSync) rethrow;
      for (final entry in _entries.values.toList()) {
        if (entry.isComplete) {
          _entries[entry.id] = entry.copyWith(
            status: OfflineDownloadStatus.failed,
            errorMessage: '离线目录保存失败，请重试',
          );
        }
      }
      await _persist();
    }
  }

  Future<T> _serializeAdmission<T>(Future<T> Function() action) {
    final operation = _admissionOperations.then((_) => action());
    _admissionOperations = operation.then<void>((_) {}, onError: (Object _) {});
    return operation;
  }

  @override
  Future<void> enqueue(MusicTrack track) {
    final account = _accountId();
    final epoch = _sessionEpoch();
    final authorizationGeneration = _authorizationGeneration?.call();
    return _serializeAdmission(
      () => _enqueue(track, account, epoch, authorizationGeneration),
    );
  }

  Future<void> _enqueue(
    MusicTrack track,
    String? account,
    int epoch,
    int? authorizationGeneration, {
    int? resumeGeneration,
    OfflineDownload? resumeEntry,
  }) async {
    await initialize();
    _checkOpen();
    if (!track.isCloud || account == null || account.isEmpty) {
      throw StateError('请先连接 115 账号，再下载云端歌曲');
    }
    if (!_admissionSessionMatches(account, epoch, authorizationGeneration)) {
      throw StateError('账号状态已改变，请重新下载');
    }
    if (track.fileSize <= 0 && !_sha1Pattern.hasMatch(track.sha1.trim())) {
      throw StateError('文件缺少大小和 SHA-1，无法安全校验，请先重新同步曲库');
    }
    if (track.fileSize > _maximumDownloadBytes) {
      throw StateError('单个离线文件上限为 16 GB');
    }
    final id = _identity(track, account);
    bool ownsResume() =>
        resumeGeneration == null ||
        ((_pauseGenerations[id] ?? 0) == resumeGeneration &&
            identical(_entries[id], resumeEntry) &&
            resumeEntry?.isPaused == true);
    if (!ownsResume()) return;
    final beforeDrain = _entries[id];
    if (beforeDrain?.isActive == true ||
        beforeDrain?.isComplete == true ||
        (resumeGeneration == null && beforeDrain?.isPaused == true)) {
      return;
    }
    // A cancelled writer must drain before another job can own its partial.
    if (_active?.id == id) await _active!.done.future;
    _checkOpen();
    if (!_admissionSessionMatches(account, epoch, authorizationGeneration)) {
      throw StateError('账号状态已改变，请重新下载');
    }
    if (!ownsResume()) return;
    final existing = _entries[id];
    if (existing?.isActive == true ||
        existing?.isComplete == true ||
        (resumeGeneration == null && existing?.isPaused == true)) {
      return;
    }
    if (_allowsDirectRecovery &&
        existing?.promotion != null &&
        await _recoverPromotion(
          existing!,
          epoch,
          authorizationGeneration,
          resumeGeneration: resumeGeneration,
        )) {
      return;
    }
    final candidate = _withRunningIntent(
      OfflineDownload(
        id: id,
        accountId: account,
        authorizationGeneration: authorizationGeneration,
        track: track,
        status: OfflineDownloadStatus.queued,
        filePath: _filePath(id, track),
        totalBytes: track.fileSize > 0
            ? track.fileSize
            : (existing?.totalBytes ?? 0),
        receivedBytes: existing?.receivedBytes ?? 0,
        contentSha1: existing?.contentSha1 ?? '',
        promotion: !_allowsDirectRecovery ? existing?.promotion : null,
        mediaReference: existing?.mediaReference,
        retainedMediaPromotions: _retainedForNewAdmission(existing),
        systemInterrupted:
            !_hasExecutionPermit || _executionPermitTargets != null,
      ),
    );
    // Reserve the largest persisted status, counters and digest before adding
    // a job. Once accepted, completing/failing it cannot make the index unreadable.
    _manifestPayload(
      {..._entries, id: candidate}.values,
      reserveCompletion: true,
    );
    await _serializeStorage(() async {
      await _scanStorage();
      _checkOpen();
      if (!ownsResume()) return;
      if (!identical(_entries[id], existing)) {
        throw StateError('下载任务已取消或移除，请重试');
      }
      _checkStorageBudget(
        storageCommittedBytes -
            _reservedBytes(existing) +
            _reservedBytes(candidate),
      );
      _entries[id] = candidate;
      _pendingAdmissions[id] = _BatchAdmission(
        candidate,
        existing,
        repair: false,
      );
    });
    if (resumeGeneration != null &&
        ((_pauseGenerations[id] ?? 0) != resumeGeneration ||
            !identical(_entries[id], candidate))) {
      _pendingAdmissions.remove(id);
      return;
    }
    try {
      await _persist(admit: [candidate]);
    } catch (_) {
      final current = _entries[id];
      if (current?.intentRevision == candidate.intentRevision) {
        _entries[id] = current!.copyWith(
          status: OfflineDownloadStatus.failed,
          systemInterrupted: false,
          errorMessage: '无法保存下载任务，请检查存储空间后重试',
        );
        _notify();
      }
      throw StateError('无法保存下载任务，请检查存储空间后重试');
    } finally {
      if (_pendingAdmissions[id]?.entry.intentRevision ==
          candidate.intentRevision) {
        _pendingAdmissions.remove(id);
      }
    }
    _checkOpen();
    if (resumeGeneration != null &&
        (_pauseGenerations[id] ?? 0) != resumeGeneration) {
      return;
    }
    final current = _entries[id];
    final interruptedAdmission =
        current != null &&
        current.systemInterrupted &&
        current.status == OfflineDownloadStatus.queued &&
        current.intent == OfflineDownloadIntent.running &&
        current.intentRevision == candidate.intentRevision &&
        current.queueOrdinal == candidate.queueOrdinal &&
        current.accountId == candidate.accountId &&
        current.authorizationGeneration == candidate.authorizationGeneration &&
        (_committedSchedule?.targets.any(
              (target) =>
                  target.entryId == current.id &&
                  target.intentRevision == current.intentRevision &&
                  target.queueOrdinal == current.queueOrdinal &&
                  target.accountId == current.accountId &&
                  target.authorizationGeneration ==
                      current.authorizationGeneration,
            ) ??
            false);
    if (!identical(current, candidate) && !interruptedAdmission) {
      throw StateError('下载任务已取消或移除，请重试');
    }
    if (!_admissionSessionMatches(account, epoch, authorizationGeneration)) {
      _entries[id] = current!.copyWith(
        status: OfflineDownloadStatus.cancelled,
        intent: OfflineDownloadIntent.cancelled,
        errorMessage: '账号状态已改变，下载已取消',
      );
      try {
        await _persist();
      } catch (_) {
        // This job is never handed to the worker. A later close/restart keeps
        // an interrupted record non-playable even if cancellation cannot flush.
      }
      _notify();
      throw StateError('账号状态已改变，请重新下载');
    }
    if (interruptedAdmission) {
      // Our own successful write already committed this exact running intent.
      // A system stop may replace its object while that write is in flight;
      // it changes execution, not admission. The stop's final checkpoint waits
      // for this ACK, so do not wait for that stop or turn it into user cancel.
      _notify();
      return;
    }
    _queue.add(id);
    _notify();
    _startWorker();
  }

  @override
  Future<void> retry(String id) {
    final account = _accountId();
    final epoch = _sessionEpoch();
    final authorizationGeneration = _authorizationGeneration?.call();
    return _scheduleRetry(id, account, epoch, authorizationGeneration);
  }

  Future<void> _scheduleRetry(
    String id,
    String? account,
    int epoch,
    int? authorizationGeneration, {
    bool resume = false,
  }) {
    final intentGeneration = _pauseGenerations[id] ?? 0;
    // Register before joining the admission queue. Cancel must also revoke a
    // retry which has not yet started hashing a failed device-owned copy.
    _retryRequests[id] = (_retryRequests[id] ?? 0) + 1;
    return _serializeAdmission(
      () => _retry(
        id,
        account,
        epoch,
        authorizationGeneration,
        intentGeneration: intentGeneration,
        resumeGeneration: resume ? intentGeneration : null,
      ),
    ).whenComplete(() {
      final remaining = (_retryRequests[id] ?? 1) - 1;
      if (remaining == 0) {
        _retryRequests.remove(id);
      } else {
        _retryRequests[id] = remaining;
      }
    });
  }

  Future<void> _retry(
    String id,
    String? account,
    int epoch,
    int? authorizationGeneration, {
    required int intentGeneration,
    int? resumeGeneration,
  }) async {
    await initialize();
    _checkOpen();
    if ((_pauseGenerations[id] ?? 0) != intentGeneration) return;
    final beforeDrain = _entries[id];
    if (beforeDrain == null ||
        beforeDrain.isActive ||
        beforeDrain.isComplete ||
        (resumeGeneration == null && beforeDrain.isPaused)) {
      return;
    }
    if (_active?.id == id) await _active!.done.future;
    _checkOpen();
    if ((_pauseGenerations[id] ?? 0) != intentGeneration) return;
    final entry = _entries[id];
    if (entry == null || entry.isActive || entry.isComplete) return;
    if (resumeGeneration != null &&
        (!entry.isPaused || (_pauseGenerations[id] ?? 0) != resumeGeneration)) {
      return;
    }
    if (resumeGeneration != null &&
        (account != entry.accountId ||
            account == null ||
            !_admissionSessionMatches(
              account,
              epoch,
              authorizationGeneration,
            ))) {
      if (identical(_entries[id], entry)) {
        _entries[id] = entry.copyWith(
          status: OfflineDownloadStatus.cancelled,
          intent: OfflineDownloadIntent.cancelled,
          errorMessage: '账号状态已改变，下载已取消',
        );
        await _persist();
        _notify();
      }
      throw StateError('账号状态已改变，下载已取消');
    }
    // Prepared recovery and durable task repair still require current account
    // authority. Desktop copies already verified as device-owned also support
    // a local catalog repair after logout, without admitting a cloud transfer.
    final authorized =
        account != null &&
        account == entry.accountId &&
        _admissionSessionMatches(account, epoch, authorizationGeneration);
    final deviceRepair =
        !authorized &&
        _authorizationGeneration == null &&
        resumeGeneration == null &&
        entry.authorizationGeneration == null &&
        entry.promotion == null &&
        _sha1Pattern.hasMatch(entry.contentSha1);
    if (!authorized && !deviceRepair) {
      throw StateError('请连接下载此歌曲时的 115 账号后重试');
    }
    if (_allowsDirectRecovery && entry.promotion != null) {
      if (await _recoverPromotion(
        entry,
        epoch,
        authorizationGeneration,
        resumeGeneration: resumeGeneration,
      )) {
        return;
      }
    }
    bool reusable;
    try {
      reusable =
          _sha1Pattern.hasMatch(entry.contentSha1) &&
          await _isVerifiedFile(entry);
    } on FileSystemException {
      throw StateError('离线文件暂时无法读取，请稍后重试');
    }
    if (resumeGeneration != null) {
      if (!identical(_entries[id], entry) ||
          (_pauseGenerations[id] ?? 0) != resumeGeneration) {
        return;
      }
      if (!_admissionSessionMatches(
        entry.accountId,
        epoch,
        authorizationGeneration,
      )) {
        _entries[id] = entry.copyWith(
          status: OfflineDownloadStatus.cancelled,
          intent: OfflineDownloadIntent.cancelled,
          errorMessage: '账号状态已改变，下载已取消',
        );
        await _persist();
        _notify();
        throw StateError('账号状态已改变，下载已取消');
      }
    }
    if (_allowsDirectRecovery && reusable) {
      _checkOpen();
      if (!identical(_entries[id], entry)) return;
      try {
        final session = deviceRepair
            ? _ResumeSession.deviceRepair(account, epoch)
            : _ResumeSession(entry.accountId, epoch, authorizationGeneration);
        final bound = deviceRepair
            ? entry
            : await _bindExplicitAuthorization(
                entry,
                session,
                resumeGeneration: resumeGeneration,
              );
        await _publishComplete(
          bound.copyWith(
            status: OfflineDownloadStatus.completed,
            totalBytes: entry.receivedBytes,
            clearPromotion: true,
            clearError: true,
          ),
          resumeSession: session,
        );
        await _cleanupCompletedStaging(_entries[id]);
      } on _DownloadCancelled {
        // A concurrent cancel/remove owns the result now.
      }
      return;
    }
    if (!identical(_entries[id], entry)) return;
    if (account != entry.accountId) {
      throw StateError('请连接下载此歌曲时的 115 账号后重试');
    }
    // Re-resolving by the stable cloud ID also works after restart: the manifest
    // deliberately contains no pick code or short-lived address.
    await _enqueue(
      entry.track,
      account,
      epoch,
      authorizationGeneration,
      resumeGeneration: resumeGeneration,
      resumeEntry: resumeGeneration == null ? null : entry,
    );
  }

  /// Re-admit old/legacy intent only for an explicit same-account command.
  /// Acknowledging the new binding precedes any prepared rename or publication;
  /// failure leaves the previous recoverable bytes and authority intact.
  Future<OfflineDownload> _bindExplicitAuthorization(
    OfflineDownload entry,
    _ResumeSession session, {
    int? resumeGeneration,
  }) async {
    void checkCurrent(OfflineDownload expected) {
      if (!identical(_entries[entry.id], expected) ||
          !_matchesResumeSession(session) ||
          (resumeGeneration != null &&
              (_pauseGenerations[entry.id] ?? 0) != resumeGeneration)) {
        throw const _DownloadCancelled();
      }
    }

    checkCurrent(entry);
    final bound = _withRunningIntent(
      entry.copyWith(
        authorizationGeneration: session.authorizationGeneration,
        clearAuthorizationGeneration: session.authorizationGeneration == null,
        status: OfflineDownloadStatus.queued,
        systemInterrupted: false,
      ),
    ).copyWith(executionAttempt: _nextExecutionAttempt());
    _manifestPayload(
      {..._entries, entry.id: bound}.values,
      reserveCompletion: true,
    );
    _entries[entry.id] = bound;
    _pendingAdmissions[entry.id] = _BatchAdmission(bound, entry, repair: true);
    try {
      await _persist(admit: [bound]);
    } catch (_) {
      if (identical(_entries[entry.id], bound)) _entries[entry.id] = entry;
      rethrow;
    } finally {
      if (_pendingAdmissions[entry.id]?.entry.intentRevision ==
          bound.intentRevision) {
        _pendingAdmissions.remove(entry.id);
      }
    }
    if (identical(_entries[entry.id], bound) &&
        !_matchesResumeSession(session)) {
      _entries[entry.id] = bound.copyWith(
        status: OfflineDownloadStatus.cancelled,
        intent: OfflineDownloadIntent.cancelled,
        systemInterrupted: false,
        errorMessage: '账号状态已改变，下载已取消',
      );
      await _persist();
      _notify();
    }
    checkCurrent(bound);
    return bound;
  }

  /// Returns only a fully rehashed native body. The journal is evidence of a
  /// prepared transaction, never permission to trust a filename or byte count.
  Future<File?> _verifiedPromotionBody(
    OfflineDownload entry, {
    void Function()? checkCurrent,
  }) async {
    final promotion = entry.promotion;
    if (promotion == null) return null;
    File? verified;
    for (final path in [entry.filePath, '${entry.filePath}.part']) {
      checkCurrent?.call();
      final type = await FileSystemEntity.type(path, followLinks: false);
      checkCurrent?.call();
      if (type == FileSystemEntityType.notFound) continue;
      if (type != FileSystemEntityType.file) {
        throw const FileSystemException('Invalid offline promotion body');
      }
      final file = File(path);
      if (await file.length() == promotion.size &&
          await const LocalContentHasher().hashFile(
                file,
                checkCancelled: checkCurrent,
              ) ==
              promotion.sha1) {
        verified ??= file;
      }
    }
    return verified;
  }

  /// Finishes an explicitly retried prepared transaction without resolving a
  /// URL. Even catalog-only recovery retains its captured account/session fence.
  Future<bool> _recoverPromotion(
    OfflineDownload entry,
    int epoch,
    int? authorizationGeneration, {
    int? resumeGeneration,
    _DownloadRun? run,
  }) async {
    final promotion = entry.promotion!;
    bool ownsEntry() =>
        !_closed &&
        _hasEntryExecutionPermit(entry) &&
        identical(_entries[entry.id], entry) &&
        (resumeGeneration == null ||
            (_pauseGenerations[entry.id] ?? 0) == resumeGeneration);
    void checkCurrent() {
      if (run != null) _checkRun(run);
      if (!ownsEntry() ||
          !_admissionSessionMatches(
            entry.accountId,
            epoch,
            authorizationGeneration,
          )) {
        throw const _DownloadCancelled();
      }
    }

    var renamed = false;
    var publishing = false;
    // Make cancellation/logout see local recovery while its full-file hash is
    // pending, just as they see a catalog-only completion queued for publish.
    _pendingCompleteIds.add(entry.id);
    try {
      checkCurrent();
      final body = await _verifiedPromotionBody(
        entry,
        checkCurrent: checkCurrent,
      );
      checkCurrent();
      if (body == null && promotion.mediaPublication?.document == null) {
        return false;
      }
      if (run == null) {
        entry = await _bindExplicitAuthorization(
          entry,
          _ResumeSession(entry.accountId, epoch, authorizationGeneration),
          resumeGeneration: resumeGeneration,
        );
      }
      checkCurrent();
      if (usesExternalMediaStore) {
        void externalCheck() {
          final current = _entries[entry.id];
          if (run != null) _checkRun(run);
          if (_closed ||
              current == null ||
              current.intentRevision != entry.intentRevision ||
              current.executionAttempt != entry.executionAttempt ||
              (resumeGeneration != null &&
                  (_pauseGenerations[entry.id] ?? 0) != resumeGeneration) ||
              !_hasEntryExecutionPermit(current) ||
              !_admissionSessionMatches(
                entry.accountId,
                epoch,
                authorizationGeneration,
              )) {
            throw const _DownloadCancelled();
          }
        }

        await _publishExternalMedia(
          entry,
          body,
          promotion,
          run: run,
          resumeSession: _ResumeSession(
            entry.accountId,
            epoch,
            authorizationGeneration,
          ),
          checkCurrent: externalCheck,
        );
        return true;
      }
      if (body == null) {
        throw const OfflineMediaStoreException(
          OfflineMediaFailure.unavailable,
          '原媒体目录仍有待恢复的音频，请先恢复目录授权或完成迁移',
        );
      }
      if (promotion.mediaPublication != null) {
        final retained = [...entry.retainedMediaPromotions, promotion];
        if (retained.length > 64) throw StateError('待处理的目录写入记录过多，请先清理后重试');
        entry = entry.copyWith(
          promotion: OfflinePromotion(
            attempt: promotion.attempt,
            size: promotion.size,
            sha1: promotion.sha1,
          ),
          retainedMediaPromotions: retained,
        );
        _entries[entry.id] = entry;
        await _persist();
        checkCurrent();
      }
      if (p.equals(body.path, '${entry.filePath}.part')) {
        await _serializeStorage(() async {
          checkCurrent();
          // A corrupt final left beside the valid prepared partial belongs to
          // this same cache identity. Keep the verified part as the recovery
          // anchor until replacing that unusable destination succeeds.
          final destinationType = await FileSystemEntity.type(
            entry.filePath,
            followLinks: false,
          );
          if (destinationType != FileSystemEntityType.notFound &&
              destinationType != FileSystemEntityType.file) {
            throw const FileSystemException('Invalid offline promotion body');
          }
          await _deleteIfPresent(File(entry.filePath));
          _ownedMediaBytes.remove(entry.filePath);
          checkCurrent();
          await body.rename(entry.filePath);
          renamed = true;
          _ownedMediaBytes.remove(body.path);
          _ownedMediaBytes[entry.filePath] = promotion.size;
        });
        checkCurrent();
      }
      publishing = true;
      await _publishComplete(
        entry.copyWith(
          authorizationGeneration: authorizationGeneration,
          clearAuthorizationGeneration: authorizationGeneration == null,
          status: OfflineDownloadStatus.completed,
          receivedBytes: promotion.size,
          totalBytes: promotion.size,
          contentSha1: promotion.sha1,
          clearPromotion: true,
          clearError: true,
        ),
        resumeSession: _ResumeSession(
          entry.accountId,
          epoch,
          authorizationGeneration,
        ),
        run: run,
      );
      // A duplicate partial or stale checkpoint is no longer needed. Failure
      // here only leaves conservatively counted bytes, never invalidates final.
      try {
        await _serializeStorage(() async {
          await _partial(entry).discard();
          await _scanStorage();
        });
      } on FileSystemException {
        // Retry/startup can clean the sidecars without another HTTP transfer.
      }
      return true;
    } on _DownloadCancelled {
      final current = _entries[entry.id];
      if (renamed &&
          !publishing &&
          !((current?.isPaused == true || current?.systemInterrupted == true) &&
              _admissionSessionMatches(
                entry.accountId,
                epoch,
                authorizationGeneration,
              ))) {
        await _serializeStorage(() async {
          await _deleteIfPresent(File(entry.filePath));
          await _scanStorage();
        });
      }
      if (ownsEntry() &&
          !_admissionSessionMatches(
            entry.accountId,
            epoch,
            authorizationGeneration,
          )) {
        _entries[entry.id] = entry.copyWith(
          status: OfflineDownloadStatus.cancelled,
          intent: OfflineDownloadIntent.cancelled,
          errorMessage: '账号状态已改变，下载已取消',
        );
        await _persist();
        _notify();
      }
      return true;
    } on FileSystemException {
      if (!ownsEntry() ||
          !_admissionSessionMatches(
            entry.accountId,
            epoch,
            authorizationGeneration,
          )) {
        return true;
      }
      throw StateError('离线文件暂时无法读取，请稍后重试');
    } finally {
      _pendingCompleteIds.remove(entry.id);
    }
  }

  /// Withdraw ownership immediately; the returned Future also waits for the
  /// real writer, admission and catalog work to drain and the intent to persist.
  /// Pausing never exposes a partial as a playable offline file.
  @override
  Future<void> pause(String id) {
    if (_closed) return Future.error(StateError('离线下载管理器已关闭'));
    final admissions = _admissionOperations;
    final completions = _completionOperations;
    var marked = false;
    _DownloadRun? run;
    final entry = _entries[id];
    if (entry != null &&
        (!entry.isComplete || _pendingCompleteIds.contains(id))) {
      marked = true;
      run = _markPaused(entry);
    }
    final operation = _finishPause(
      id,
      run,
      marked: marked,
      admissions: admissions,
      completions: completions,
    );
    _pauseOperations = Future.wait([_pauseOperations, operation])
        .then<void>((_) {}, onError: (Object _) {});
    if (marked) _notify();
    return operation;
  }

  _DownloadRun? _markPaused(OfflineDownload entry) {
    final id = entry.id;
    _pauseGenerations[id] = (_pauseGenerations[id] ?? 0) + 1;
    _queue.removeWhere((queued) => queued == id);
    final run = _active?.id == id ? _active : null;
    run?.pause();
    // Replace even an already-paused value: this revokes a concurrent catalog
    // repair or a queued resume which captured the previous user intent.
    _entries[id] = entry.copyWith(
      status: OfflineDownloadStatus.paused,
      intent: OfflineDownloadIntent.paused,
      intentRevision: _nextIntentRevision(),
      systemInterrupted: false,
      clearError: true,
    );
    return run;
  }

  Future<void> _finishPause(
    String id,
    _DownloadRun? run, {
    required bool marked,
    required Future<void> admissions,
    required Future<void> completions,
  }) async {
    await (_initializing ?? initialize());
    if (!marked && !_closed) {
      final entry = _entries[id];
      if (entry == null ||
          (entry.isComplete && !_pendingCompleteIds.contains(id))) {
        return;
      }
      run = _markPaused(entry);
      _notify();
    }
    if (run != null) await run.done.future;
    await admissions;
    await completions.catchError((Object _) {});
    // An in-flight repair may only join the completion gate after its hash or
    // manifest write finishes. Identity revocation prevents it from publishing.
    await _completionOperations.catchError((Object _) {});
    if (_lockHeld) await _persist();
    _notify();
  }

  /// Explicitly resume only user-paused jobs. A later pause invalidates this
  /// request even if it was waiting behind another batch's admission gate.
  @override
  Future<void> resume(String id) {
    final account = _accountId();
    final epoch = _sessionEpoch();
    final authorizationGeneration = _authorizationGeneration?.call();
    return _scheduleRetry(
      id,
      account,
      epoch,
      authorizationGeneration,
      resume: true,
    );
  }

  /// Revoke only system execution authority, preserving each running task's
  /// durable user intent. The acknowledgement waits for real writers, partial
  /// checkpoints, admissions and catalog publication to finish withdrawing.
  /// Unlike [close], this retains the directory owner and does not cancel jobs.
  Future<void> suspendForSystem() {
    if (_closed) return Future.error(StateError('离线下载管理器已关闭'));
    _executionGeneration++;
    _executionHostGeneration++;
    _executionPermitted = false;
    final admissions = _admissionOperations;
    final completions = _completionOperations;
    final resolutions = _sourceResolutions.toList();
    _markSystemInterrupted();
    final operation = _finishSystemSuspend(
      admissions,
      completions,
      resolutions,
    );
    _systemOperations = Future.wait([_systemOperations, operation])
        .then<void>((_) {}, onError: (Object _) {});
    _notify();
    return operation;
  }

  /// Withdraws execution and confirms a quiescent manifest/catalog before the
  /// Owner installs its persistent restore reservation. The Owner must first
  /// close public RPC/host/scheduler admission and drain accepted public calls:
  /// remove and local-file integrity resolution are not serialized by these
  /// internal tails. This method is not itself a public-work admission gate.
  ///
  /// A cold, persistently blocked Owner must remain cold. Only an initialization
  /// already accepted by the Owner is awaited; this never calls initialize,
  /// opens a directory lease, or creates an empty catalog by itself.
  Future<void> drainForMaintenance() {
    if (_closed) return Future.error(StateError('离线下载管理器已关闭'));
    final existing = _maintenanceDrain;
    if (existing != null) return existing;
    final completion = Completer<void>();
    final operation = completion.future;
    _maintenanceDrain = operation;

    // Install the shared future before notification can reenter this method.
    // This tail deliberately never joins _systemOperations: a prior host or
    // resume may be waiting for that tail while maintenance is draining it.
    _executionGeneration++;
    _executionHostGeneration++;
    _executionPermitted = false;
    _markSystemInterrupted();
    unawaited(() async {
      try {
        // Historical command failures establish neither a live writer nor a
        // successful current checkpoint. Drain them physically, then require
        // fresh manifest/catalog acknowledgements below. This also permits an
        // explicit retry after a transient final write failed last time.
        final historicalFailures = await _settleMaintenanceFixedPoint(
          allowHistoricalFailures: true,
        );
        _checkOpen();
        if (_lockHeld) {
          // Old admissions can have committed after the synchronous revocation.
          // Confirm their final interrupted state and current catalog before
          // any restore fence is installed. Actual write failures propagate.
          _markSystemInterrupted();
          await _persist();
          await _syncCatalog();
          await _settleMaintenanceFixedPoint(
            ignoredFailures: historicalFailures,
          );
          _checkOpen();
        }
        completion.complete();
      } catch (error, stackTrace) {
        completion.completeError(error, stackTrace);
      } finally {
        if (identical(_maintenanceDrain, operation)) _maintenanceDrain = null;
      }
    }());
    _notify();
    return operation;
  }

  Future<Set<Future<void>>> _settleMaintenanceFixedPoint({
    bool allowHistoricalFailures = false,
    Set<Future<void>> ignoredFailures = const {},
  }) async {
    Object? failure;
    StackTrace? failureStack;
    final historicalFailures = HashSet<Future<void>>.identity();
    Future<void> settle(
      Future<void> future, {
      bool initialization = false,
    }) async {
      try {
        await future;
      } on _DownloadCancelled {
        // Revocation normally cancels a completion's publication. Its actual
        // rollback/checkpoint still settles before the final confirmation.
      } catch (error, stackTrace) {
        // A failed initialization is permanently cached by the manager and
        // cannot be repaired by publishing from an incompletely opened store.
        if (!initialization) {
          if (allowHistoricalFailures) {
            historicalFailures.add(future);
            return;
          }
          if (ignoredFailures.contains(future)) return;
        }
        failure ??= error;
        failureStack ??= stackTrace;
      }
    }

    while (true) {
      final initialization = _initializing;
      final worker = _worker;
      final admissions = _admissionOperations;
      final completions = _completionOperations;
      final storage = _storageOperations;
      final pauses = _pauseOperations;
      final system = _systemOperations;
      final catalog = _catalog;
      final persistence = _persistence;
      final resolutions = _sourceResolutions.toList();
      await Future.wait([
        if (initialization != null)
          settle(initialization, initialization: true),
        if (worker != null) settle(worker),
        settle(admissions),
        settle(completions),
        settle(storage),
        settle(pauses),
        settle(system),
        settle(catalog),
        settle(persistence),
        for (final resolution in resolutions) settle(resolution),
      ]);
      if (identical(initialization, _initializing) &&
          identical(worker, _worker) &&
          identical(admissions, _admissionOperations) &&
          identical(completions, _completionOperations) &&
          identical(storage, _storageOperations) &&
          identical(pauses, _pauseOperations) &&
          identical(system, _systemOperations) &&
          identical(catalog, _catalog) &&
          identical(persistence, _persistence) &&
          _sourceResolutions.isEmpty) {
        if (failure != null) {
          Error.throwWithStackTrace(failure!, failureStack!);
        }
        return historicalFailures;
      }
    }
  }

  void _markSystemInterrupted() {
    _queue.clear();
    _active?.suspend();
    for (final entry in _entries.values.toList()) {
      if (entry.isActive ||
          (entry.isComplete && _pendingCompleteIds.contains(entry.id))) {
        if (_deviceRepairIds.contains(entry.id)) {
          // A desktop catalog repair carries no transfer intent. Suspending it
          // must not create a queued download that could later fetch a missing
          // local body under a newly restored account.
          _entries[entry.id] = entry.copyWith(
            status: OfflineDownloadStatus.failed,
            systemInterrupted: false,
            clearError: true,
          );
          continue;
        }
        _entries[entry.id] = entry.copyWith(
          status: OfflineDownloadStatus.queued,
          systemInterrupted: true,
          clearError: true,
        );
      }
    }
  }

  Future<void> _finishSystemSuspend(
    Future<void> admissions,
    Future<void> completions,
    List<Future<void>> resolutions,
  ) async {
    await (_initializing ?? initialize());
    await _worker;
    // The resolver can belong to the shared account runtime rather than the
    // audio stream's HTTP client. Withdraw publication immediately, but do not
    // acknowledge system drain until this old generation's callbacks settle.
    // The host still owns cancellation/drain of its underlying account client.
    await Future.wait(resolutions);
    await admissions;
    await completions.catchError((Object _) {});
    await _completionOperations.catchError((Object _) {});
    await _storageOperations;
    await _pauseOperations;
    if (_closed) return;
    // An admission may have captured its candidate before permission was
    // revoked. After its durable acknowledgement it must still be interrupted.
    _markSystemInterrupted();
    if (_lockHeld) await _persist();
    _notify();
  }

  /// Grant a fresh host execution permit for the current account/session and
  /// acknowledged durable authorization. Old or legacy tasks are not rebound
  /// by this permission; only an explicit user admission can do that.
  /// A user pause/cancel remains authoritative and is never resumed here.
  Future<void> resumeAfterSystem({
    required String accountId,
    required int sessionEpoch,
    int? authorizationGeneration,
    Iterable<OfflineScheduleTarget>? permittedTargets,
  }) async {
    _checkOpen();
    if (_mediaMigrationBlocked) throw StateError('离线目录迁移尚未完成，请重试迁移');
    final targets = permittedTargets == null
        ? null
        : Map<String, OfflineScheduleTarget>.unmodifiable({
            for (final target in permittedTargets) target.entryId: target,
          });
    final generation = _executionGeneration;
    await _systemOperations;
    await _serializeAdmission(() async {
      await initialize();
      _checkOpen();
      if (generation != _executionGeneration ||
          !_admissionSessionMatches(
            accountId,
            sessionEpoch,
            authorizationGeneration,
          )) {
        throw StateError('下载执行许可已失效，请重新获取');
      }
      _executionPermitSession = _ResumeSession(
        accountId,
        sessionEpoch,
        authorizationGeneration,
      );
      _executionPermitTargets = targets;
      _executionPermitted = true;
      _queue.clear();
      final ordered = _entries.values.toList()
        ..sort((a, b) => a.queueOrdinal.compareTo(b.queueOrdinal));
      for (final entry in ordered) {
        if (entry.status != OfflineDownloadStatus.queued ||
            !_scheduleEligible(entry)) {
          continue;
        }
        if (entry.accountId != accountId ||
            entry.authorizationGeneration != authorizationGeneration) {
          _entries[entry.id] = entry.copyWith(
            status: OfflineDownloadStatus.cancelled,
            intent: OfflineDownloadIntent.cancelled,
            systemInterrupted: false,
            errorMessage: '账号状态已改变，下载已取消',
          );
          continue;
        }
        if (!_hasEntryExecutionPermit(entry)) {
          _entries[entry.id] = entry.copyWith(systemInterrupted: true);
          continue;
        }
        _entries[entry.id] = entry.copyWith(systemInterrupted: false);
        _queue.add(entry.id);
      }
      try {
        await _persist();
      } catch (_) {
        _executionPermitted = false;
        _markSystemInterrupted();
        rethrow;
      }
      if (generation != _executionGeneration ||
          !_admissionSessionMatches(
            accountId,
            sessionEpoch,
            authorizationGeneration,
          )) {
        _executionPermitted = false;
        _markSystemInterrupted();
        await _persist();
        throw StateError('下载执行许可已失效，请重新获取');
      }
      _notify();
      _startWorker();
    });
  }

  /// Activates a resident desktop host without borrowing an account's system
  /// job permit. The host remains permitted across later logins; every queued
  /// task still needs its own current account and durable authorization.
  /// Paused/cancelled tasks and other accounts' interrupted intent are retained.
  ///
  /// Concurrent calls share one acknowledgement. A call after an account change
  /// refreshes that attempt's requested authority before any worker is started.
  /// A system/maintenance stop always rejects the old shared attempt; callers
  /// must request a new permit after that stop and failed attempt have settled.
  /// Failure retains this manager and requires an explicit retry; it never
  /// creates another directory owner or changes a task's user intent.
  Future<void> resumeForegroundExecution() {
    try {
      _checkOpen();
      if (_maintenanceDrain != null || _mediaMigrationBlocked) {
        throw StateError('离线维护仍在排空，请等待完成后重试');
      }
      _foregroundResumeRequest = _currentForegroundExecutionRequest;
    } catch (error, stack) {
      return Future.error(error, stack);
    }
    final existing = _foregroundResuming;
    if (existing != null) return existing;
    final completion = Completer<void>();
    final operation = completion.future;
    _foregroundResuming = operation;
    final hostGeneration = _executionHostGeneration;
    // Capture the preceding tail before registering this operation. Waiting on
    // the newly combined tail from inside itself would deadlock a system stop.
    final precedingSystem = _systemOperations;
    _systemOperations = Future.wait([precedingSystem, operation])
        .then<void>((_) {}, onError: (Object _, StackTrace _) {});
    unawaited(() async {
      try {
        await precedingSystem;
        await _serializeAdmission(() async {
          await initialize();
          while (true) {
            _checkOpen();
            final request = _foregroundResumeRequest!;
            if (hostGeneration != _executionHostGeneration ||
                request != _currentForegroundExecutionRequest) {
              throw StateError('前台下载执行许可已失效，请重试');
            }
            _queue.clear();
            final resumable = <String>[];
            final ordered = _entries.values.toList()
              ..sort((a, b) => a.queueOrdinal.compareTo(b.queueOrdinal));
            for (final entry in ordered) {
              if (entry.status != OfflineDownloadStatus.queued ||
                  !_scheduleEligible(entry)) {
                continue;
              }
              final account = request.account;
              final authorized =
                  account != null &&
                  account.isNotEmpty &&
                  _admissionSessionMatches(
                    account,
                    request.epoch,
                    request.authorizationGeneration,
                  ) &&
                  entry.accountId == account &&
                  entry.authorizationGeneration ==
                      request.authorizationGeneration;
              _entries[entry.id] = entry.copyWith(
                systemInterrupted: !authorized,
              );
              if (authorized) resumable.add(entry.id);
            }
            await _persist();
            _checkOpen();
            if (hostGeneration != _executionHostGeneration) {
              throw StateError('前台下载执行许可已失效，请重试');
            }
            // A later explicit call can refresh the requested login while the
            // manifest is writing. Rebuild before granting any execution. A
            // stop without a newer explicit request remains a failed grant.
            if (request != _foregroundResumeRequest) continue;
            if (hostGeneration != _executionHostGeneration ||
                request != _currentForegroundExecutionRequest) {
              throw StateError('前台下载执行许可已失效，请重试');
            }
            _executionPermitSession = null;
            _executionPermitTargets = null;
            _executionPermitted = true;
            _queue.addAll(resumable);
            _notify();
            if (request != _foregroundResumeRequest) continue;
            _checkOpen();
            if (hostGeneration != _executionHostGeneration ||
                request != _currentForegroundExecutionRequest) {
              throw StateError('前台下载执行许可已失效，请重试');
            }
            _startWorker();
            return;
          }
        });
        completion.complete();
      } catch (_, stack) {
        if (!_closed) {
          _executionPermitted = false;
          _markSystemInterrupted();
          _notify();
        }
        completion.completeError(StateError('前台下载执行许可未能确认，请重试'), stack);
      } finally {
        if (identical(_foregroundResuming, operation)) {
          _foregroundResuming = null;
          _foregroundResumeRequest = null;
        }
      }
    }());
    return operation;
  }

  _ForegroundExecutionRequest get _currentForegroundExecutionRequest => (
    generation: _executionGeneration,
    account: _accountId(),
    epoch: _sessionEpoch(),
    authorizationGeneration: _authorizationGeneration?.call(),
  );

  /// Admit a selection with linear-size preflight and one manifest commit.
  /// Invalid items fail independently; local, duplicate and already admitted
  /// items are skipped. Storage failure never counts an uncommitted job as
  /// accepted. A verified failed copy is repaired without downloading again.
  @override
  Future<OfflineEnqueueBatchResult> enqueueBatch(Iterable<MusicTrack> tracks) {
    final input = List<MusicTrack>.of(tracks);
    final account = _accountId();
    final epoch = _sessionEpoch();
    final authorizationGeneration = _authorizationGeneration?.call();
    return _serializeAdmission(
      () => _enqueueBatch(input, account, epoch, authorizationGeneration),
    );
  }

  Future<OfflineEnqueueBatchResult> _enqueueBatch(
    List<MusicTrack> input,
    String? account,
    int epoch,
    int? authorizationGeneration,
  ) async {
    var skipped = input.where((track) => !track.isCloud).length;
    final cloud = input.where((track) => track.isCloud).toList();
    if (cloud.isEmpty) {
      return OfflineEnqueueBatchResult(
        accepted: 0,
        skipped: skipped,
        failed: 0,
      );
    }
    try {
      await initialize();
      _checkOpen();
    } catch (_) {
      return OfflineEnqueueBatchResult(
        accepted: 0,
        skipped: skipped,
        failed: cloud.length,
      );
    }
    if (account == null ||
        account.isEmpty ||
        !_admissionSessionMatches(account, epoch, authorizationGeneration)) {
      return OfflineEnqueueBatchResult(
        accepted: 0,
        skipped: skipped,
        failed: cloud.length,
      );
    }
    var failed = 0;
    final seen = <String>{};
    final admissions = <_BatchAdmission>[];
    final recovered = <OfflineDownload>[];
    for (final track in cloud) {
      final id = _identity(track, account);
      if (!seen.add(id)) {
        skipped++;
        continue;
      }
      var existing = _entries[id];
      if (existing?.isActive == true ||
          existing?.isComplete == true ||
          existing?.isPaused == true) {
        skipped++;
        continue;
      }
      // A cancelled writer drains outside the completion queue: it may itself
      // still be waiting for an earlier completion operation to finish.
      if (_active?.id == id) await _active!.done.future;
      existing = _entries[id];
      if (!_admissionSessionMatches(account, epoch, authorizationGeneration)) {
        failed++;
        continue;
      }
      if (existing?.isActive == true ||
          existing?.isComplete == true ||
          existing?.isPaused == true) {
        skipped++;
        continue;
      }
      if (_allowsDirectRecovery && existing?.promotion != null) {
        try {
          // Run before joining the batch's completion operation: recovery's
          // catalog publication uses that same gate and must not await itself.
          if (await _recoverPromotion(
            existing!,
            epoch,
            authorizationGeneration,
          )) {
            final completed = _entries[id];
            if (completed?.isComplete == true) {
              recovered.add(completed!);
            } else {
              failed++;
            }
            continue;
          }
        } catch (_) {
          failed++;
          continue;
        }
      }
      var repair = false;
      if (_allowsDirectRecovery &&
          existing != null &&
          _sha1Pattern.hasMatch(existing.contentSha1)) {
        try {
          repair = await _isVerifiedFile(existing);
        } on FileSystemException {
          failed++;
          continue;
        }
      }
      if (!repair &&
          ((track.fileSize <= 0 && !_sha1Pattern.hasMatch(track.sha1.trim())) ||
              track.fileSize > _maximumDownloadBytes)) {
        failed++;
        continue;
      }
      final candidate = _withRunningIntent(
        repair
            ? existing!.copyWith(
                authorizationGeneration: authorizationGeneration,
                clearAuthorizationGeneration: authorizationGeneration == null,
                status: OfflineDownloadStatus.completed,
                totalBytes: existing.receivedBytes,
                clearPromotion: true,
                clearError: true,
              )
            : OfflineDownload(
                id: id,
                accountId: account,
                authorizationGeneration: authorizationGeneration,
                track: track,
                status: OfflineDownloadStatus.queued,
                filePath: _filePath(id, track),
                totalBytes: track.fileSize > 0
                    ? track.fileSize
                    : (existing?.totalBytes ?? 0),
                receivedBytes: existing?.receivedBytes ?? 0,
                contentSha1: existing?.contentSha1 ?? '',
                promotion: !_allowsDirectRecovery ? existing?.promotion : null,
                mediaReference: existing?.mediaReference,
                retainedMediaPromotions: _retainedForNewAdmission(existing),
                systemInterrupted:
                    !_hasExecutionPermit || _executionPermitTargets != null,
              ),
      );
      admissions.add(_BatchAdmission(candidate, existing, repair: repair));
    }
    final operation = _completionOperations
        .catchError((Object _) {})
        .then(
          (_) => _commitBatch(
            admissions,
            account,
            epoch,
            authorizationGeneration,
            skipped,
            failed,
          ),
        );
    _completionOperations = operation.then<void>(
      (_) {},
      onError: (Object _) {},
    );
    final committed = await operation;
    var recoveredCount = 0;
    for (final entry in recovered) {
      // A later cancel/remove can supersede an earlier recovery while the rest
      // of this selection is still being inspected or saved.
      if (identical(_entries[entry.id], entry) && entry.isComplete) {
        recoveredCount++;
      }
    }
    return OfflineEnqueueBatchResult(
      accepted: committed.accepted + recoveredCount,
      skipped: committed.skipped,
      failed: committed.failed + recovered.length - recoveredCount,
    );
  }

  bool _generationMatches(int? generation) {
    final current = _authorizationGeneration;
    if (current == null) return generation == null;
    return generation != null &&
        generation > 0 &&
        generation <= OfflineDownload.maximumAuthorizationGeneration &&
        generation == current();
  }

  bool _admissionSessionMatches(
    String account,
    int epoch,
    int? authorizationGeneration,
  ) =>
      !_closed &&
      account == _accountId() &&
      epoch == _sessionEpoch() &&
      _generationMatches(authorizationGeneration);

  Future<OfflineEnqueueBatchResult> _commitBatch(
    List<_BatchAdmission> admissions,
    String account,
    int epoch,
    int? authorizationGeneration,
    int skipped,
    int failed,
  ) async {
    final staged = <_BatchAdmission>[];
    await _serializeStorage(() async {
      try {
        await _scanStorage();
      } on FileSystemException {
        failed += admissions.length;
        return;
      }
      if (_admissionSessionMatches(account, epoch, authorizationGeneration)) {
        // Encode each existing reserved record once, then account for each
        // candidate's delta. Re-encoding the full selection per item was O(N²).
        final sizes = {
          for (final entry in _entries.values)
            entry.id: _reservedEntryBytes(entry),
        };
        var count = sizes.length;
        var bytes =
            _reservedManifestHeaderBytes +
            sizes.values.fold(0, (sum, size) => sum + size) +
            (count > 0 ? count - 1 : 0);
        var committed = storageCommittedBytes;
        for (final admission in admissions) {
          final stagedAdmission = _hasEntryExecutionPermit(admission.entry)
              ? admission
              : _BatchAdmission(
                  admission.entry.copyWith(
                    status: OfflineDownloadStatus.queued,
                    systemInterrupted: true,
                    clearError: true,
                  ),
                  admission.previous,
                  repair: false,
                );
          final candidate = stagedAdmission.entry;
          if (!identical(_entries[candidate.id], admission.previous)) {
            failed++;
            continue;
          }
          final previousSize = sizes[candidate.id];
          final size = _reservedEntryBytes(candidate);
          final nextCount = count + (previousSize == null ? 1 : 0);
          final nextBytes =
              bytes +
              size -
              (previousSize ?? 0) +
              (previousSize == null && count > 0 ? 1 : 0);
          final nextCommitted =
              committed -
              _reservedBytes(admission.previous) +
              _reservedBytes(candidate);
          if (nextCount > _maximumEntries ||
              nextBytes + _mediaManifestReservedBytes > _maximumManifestBytes ||
              (_storageQuotaBytes != null &&
                  nextCommitted > _storageQuotaBytes!)) {
            failed++;
            continue;
          }
          count = nextCount;
          bytes = nextBytes;
          committed = nextCommitted;
          sizes[candidate.id] = size;
          staged.add(stagedAdmission);
          _entries[candidate.id] = candidate;
          _pendingAdmissions[candidate.id] = stagedAdmission;
          if (stagedAdmission.repair) _pendingCompleteIds.add(candidate.id);
        }
      } else {
        failed += admissions.length;
      }
    });
    if (staged.isEmpty) {
      return OfflineEnqueueBatchResult(
        accepted: 0,
        skipped: skipped,
        failed: failed,
      );
    }
    var persisted = false;
    var catalogSaved = false;
    final repairs = staged.where((admission) => admission.repair).toList();
    try {
      await _persist(admit: staged.map((value) => value.entry));
      persisted = true;
      if (_hasExecutionPermit &&
          repairs.isNotEmpty &&
          _admissionSessionMatches(account, epoch, authorizationGeneration)) {
        await _syncCatalog(
          candidates: [for (final item in repairs) item.entry],
          session: _ResumeSession(account, epoch, authorizationGeneration),
        );
        catalogSaved = true;
      }
    } catch (_) {
      // All staged entries still retain their prior verified digest. A failed
      // catalog repair therefore remains a stable, retryable library identity.
    }
    var accepted = 0;
    var rolledBack = false;
    var repairOwnershipChanged = false;
    var interruptedSaved = false;
    if (persisted &&
        staged.any(
          (admission) =>
              _entries[admission.entry.id]?.systemInterrupted == true,
        )) {
      try {
        // System withdrawal can replace a candidate while its first manifest
        // write is pending. ACK its retained running intent only after that
        // replacement has itself been durably recorded.
        await _persist();
        interruptedSaved = true;
      } catch (_) {
        // The batch cannot claim acceptance without durable user intent.
      }
    }
    for (final admission in staged) {
      final candidate = admission.entry;
      if (_pendingAdmissions[candidate.id]?.entry.intentRevision ==
          candidate.intentRevision) {
        _pendingAdmissions.remove(candidate.id);
      }
      final owned = identical(_entries[candidate.id], candidate);
      final interrupted = _entries[candidate.id]?.systemInterrupted == true;
      final success =
          persisted &&
          _admissionSessionMatches(account, epoch, authorizationGeneration) &&
          ((owned && (!admission.repair || catalogSaved)) ||
              (interrupted && interruptedSaved));
      if (success) {
        accepted++;
        if (!admission.repair && !interrupted) _queue.add(candidate.id);
      } else {
        failed++;
        if (admission.repair && !owned) repairOwnershipChanged = true;
        final current = _entries[candidate.id];
        if (owned || current?.intentRevision == candidate.intentRevision) {
          _entries[candidate.id] = current!.copyWith(
            status:
                _admissionSessionMatches(
                  account,
                  epoch,
                  authorizationGeneration,
                )
                ? OfflineDownloadStatus.failed
                : OfflineDownloadStatus.cancelled,
            intent:
                _admissionSessionMatches(
                  account,
                  epoch,
                  authorizationGeneration,
                )
                ? OfflineDownloadIntent.running
                : OfflineDownloadIntent.cancelled,
            systemInterrupted: false,
            errorMessage: persisted ? '离线目录保存失败，请重试' : '无法保存下载任务，请检查存储空间后重试',
          );
          rolledBack = true;
        }
      }
      if (admission.repair) _pendingCompleteIds.remove(candidate.id);
    }
    if (persisted && rolledBack) {
      try {
        await _persist();
      } catch (_) {
        // Never expose a failed repair; restart must verify again before play.
      }
    }
    if (repairs.isNotEmpty &&
        (!catalogSaved || rolledBack || repairOwnershipChanged)) {
      try {
        await _syncCatalog();
      } catch (_) {
        // Verified placeholders remain available for a later catalog retry.
      }
    }
    _notify();
    _startWorker();
    return OfflineEnqueueBatchResult(
      accepted: accepted,
      skipped: skipped,
      failed: failed,
    );
  }

  @override
  Future<void> cancel(String id) async {
    // Revoke earlier requests before the first await. A subsequent explicit
    // retry belongs to a newer intent even while the old writer is draining.
    _pauseGenerations[id] = (_pauseGenerations[id] ?? 0) + 1;
    await initialize();
    final entry = _entries[id];
    final active = _active;
    if (entry == null ||
        (!entry.isActive &&
            !entry.isPaused &&
            active?.id != id &&
            (entry.isComplete || !_retryRequests.containsKey(id)) &&
            !_pendingCompleteIds.contains(id))) {
      return;
    }
    _queue.remove(id);
    if (active?.id == id) active!.cancel();
    _entries[id] = entry.copyWith(
      status: OfflineDownloadStatus.cancelled,
      intent: OfflineDownloadIntent.cancelled,
      intentRevision: _nextIntentRevision(),
      systemInterrupted: false,
      clearError: true,
    );
    await _persist();
    _notify();
    if (active?.id == id) await active!.done.future;
  }

  void cancelForSessionChange() {
    _executionGeneration++;
    if (_executionPermitSession != null) _executionPermitted = false;
    _queue.clear();
    _active?.cancel();
    var changed = false;
    for (final entry in _entries.values.toList()) {
      if (!entry.isActive &&
          !entry.isPaused &&
          entry.id != _active?.id &&
          (entry.isComplete || !_retryRequests.containsKey(entry.id)) &&
          !_pendingCompleteIds.contains(entry.id)) {
        continue;
      }
      _pauseGenerations[entry.id] = (_pauseGenerations[entry.id] ?? 0) + 1;
      _entries[entry.id] = entry.copyWith(
        status: OfflineDownloadStatus.cancelled,
        intent: OfflineDownloadIntent.cancelled,
        intentRevision: _nextIntentRevision(),
        systemInterrupted: false,
        errorMessage: '账号状态已改变，下载已取消',
      );
      changed = true;
    }
    if (changed) {
      unawaited(_persist().catchError((Object _) {}));
      _notify();
    }
  }

  @override
  Future<void> remove(String id) async {
    await initialize();
    _checkOpen();
    final admissions = _admissionOperations;
    final completions = _completionOperations;
    await cancel(id);
    // Local prepared recovery owns a real reader/rename under the admission
    // gate without a network _active run. Revoke first, then drain those actual
    // owners before touching their files or reporting successful removal.
    await admissions.catchError((Object _) {});
    await completions.catchError((Object _) {});
    await _completionOperations.catchError((Object _) {});
    _checkOpen();
    final entry = _entries[id];
    if (entry == null) return;
    try {
      await _serializeStorage(() async {
        await _partial(entry).discard();
        await _removeExternalMedia(entry);
        await _deleteIfPresent(File(entry.filePath));
        await _scanStorage();
      });
    } on Object {
      _entries[id] = entry.copyWith(errorMessage: '无法删除离线文件，请停止播放后重试');
      await _persist();
      _notify();
      throw StateError('无法删除离线文件，请停止播放后重试');
    }
    _entries.remove(id);
    try {
      await _persist();
      await _syncCatalog();
    } catch (_) {
      _entries[id] = entry.copyWith(
        status: OfflineDownloadStatus.failed,
        errorMessage: '离线目录保存失败，请重试删除',
      );
      await _persist();
      _notify();
      throw StateError('离线目录保存失败，请重试删除');
    }
    _notify();
  }

  @override
  Future<PlaybackSource?> resolveLocalSource(MusicTrack track) async {
    if (_closed) return null;
    await initialize();
    final entry = entryFor(track);
    if (entry == null || !entry.isComplete) return null;
    final account = _accountId();
    final epoch = _sessionEpoch();
    final authorizationGeneration = _authorizationGeneration?.call();
    try {
      final file = File(entry.filePath);
      if (!await _isVerifiedFile(entry)) {
        throw const _DownloadFailure('离线文件缺失或校验失败，请重新下载');
      }
      if (_closed || !identical(_entries[entry.id], entry)) return null;
      // Device-owned offline identities remain usable after logout. The cloud
      // shortcut must not cross a session change during the integrity read.
      if (track.isCloud &&
          (account != _accountId() ||
              epoch != _sessionEpoch() ||
              !_generationMatches(authorizationGeneration))) {
        return null;
      }
      return PlaybackSource(
        trackId: track.id,
        uri: entry.mediaReference?.uri ?? file.uri,
      );
    } on OfflineMediaStoreException {
      return null;
    } on FileSystemException {
      // Contention/temporary access errors reject only this attempt. They do
      // not establish corruption and must not invalidate a verified copy.
      return null;
    } catch (_) {
      if (identical(_entries[entry.id], entry)) {
        _entries[entry.id] = entry.copyWith(
          status: OfflineDownloadStatus.failed,
          errorMessage: '离线文件缺失或校验失败，请重新下载',
        );
        await _persist();
        try {
          await _syncCatalog();
        } catch (_) {
          // A retry/delete remains available to reconcile the local catalog.
        }
        _notify();
      }
      return null;
    }
  }

  void _startWorker() {
    if (_closed || !_hasExecutionPermit || _worker != null) return;
    final worker = _drainQueue();
    _worker = worker;
    unawaited(
      worker.whenComplete(() {
        _worker = null;
        if (!_closed && _hasExecutionPermit && _queue.isNotEmpty) {
          _startWorker();
        }
      }),
    );
  }

  Future<void> _drainQueue() async {
    while (!_closed && _hasExecutionPermit && _queue.isNotEmpty) {
      final id = _queue.removeFirst();
      var entry = _entries[id];
      if (entry == null ||
          entry.status != OfflineDownloadStatus.queued ||
          !_scheduleEligible(entry) ||
          !_hasEntryExecutionPermit(entry)) {
        continue;
      }
      final queuedEntry = entry;
      try {
        entry = queuedEntry.copyWith(executionAttempt: _nextExecutionAttempt());
      } on StateError {
        _entries[id] = queuedEntry.copyWith(
          status: OfflineDownloadStatus.failed,
          errorMessage: '下载执行版本已达上限，请备份后重建离线目录',
        );
        await _persist();
        _notify();
        continue;
      }
      _entries[id] = entry;
      final run = _DownloadRun(
        id,
        entry.accountId,
        _sessionEpoch(),
        entry.authorizationGeneration,
        entry.intentRevision,
        entry.executionAttempt,
      );
      _active = run;
      try {
        // A cold host must never reuse a previous execution identity. Flush
        // the new fence before source resolution, prepared recovery or I/O.
        await _persist();
        _checkRun(run);
        if (entry.promotion != null &&
            await _recoverPromotion(
              entry,
              run.epoch,
              run.authorizationGeneration,
              run: run,
            )) {
          continue;
        }
        _checkRun(run);
        if (_sha1Pattern.hasMatch(entry.contentSha1) &&
            await _isVerifiedFile(entry)) {
          _checkRun(run);
          await _publishComplete(
            entry.copyWith(
              status: OfflineDownloadStatus.completed,
              totalBytes: entry.receivedBytes,
              clearPromotion: true,
              clearError: true,
            ),
            run: run,
          );
          await _cleanupCompletedStaging(_entries[id]);
          continue;
        }
        await _download(entry, run);
      } catch (error) {
        final beforeInspection = _entries[id];
        if (beforeInspection != null && !beforeInspection.isComplete) {
          var retainedBytes = beforeInspection.receivedBytes;
          if (!_sha1Pattern.hasMatch(beforeInspection.contentSha1)) {
            File? preparedBody;
            try {
              if (beforeInspection.promotion != null) {
                preparedBody = await _verifiedPromotionBody(beforeInspection);
              }
            } on FileSystemException {
              // A missing/inaccessible prepared body must not crash the queue's
              // failure handler or revive a task that was removed meanwhile.
            }
            retainedBytes = preparedBody == null
                ? await _partial(beforeInspection).inspectProgress()
                : beforeInspection.promotion!.size;
          }
          // Inspection is asynchronous. Pause/cancel/logout/remove can replace
          // the entry while its checkpoint is read; only the final owner may
          // decide the status, and an absent/completed entry is never revived.
          final current = _entries[id];
          if (current == null ||
              current.isComplete ||
              !identical(_active, run) ||
              current.executionAttempt != run.executionAttempt) {
            continue;
          }
          final paused = current.isPaused && _sameSession(run);
          final interrupted =
              !paused &&
              current.systemInterrupted &&
              run.systemSuspended &&
              _sameSession(run);
          final cancelled =
              !paused &&
              !interrupted &&
              (current.status == OfflineDownloadStatus.cancelled ||
                  run.isCancelled ||
                  _closed ||
                  !_sameSession(run));
          if (_sha1Pattern.hasMatch(current.contentSha1)) {
            retainedBytes = current.receivedBytes;
          }
          _entries[id] = current.copyWith(
            receivedBytes: retainedBytes,
            status: paused
                ? OfflineDownloadStatus.paused
                : interrupted
                ? OfflineDownloadStatus.queued
                : cancelled
                ? OfflineDownloadStatus.cancelled
                : OfflineDownloadStatus.failed,
            systemInterrupted: interrupted,
            intent: paused
                ? OfflineDownloadIntent.paused
                : cancelled
                ? OfflineDownloadIntent.cancelled
                : OfflineDownloadIntent.running,
            errorMessage: paused || cancelled || interrupted
                ? null
                : error is _DownloadFailure
                ? error.message
                : error is StateError && error.message == _quotaExceededMessage
                ? _quotaExceededMessage
                : error is OfflineMediaStoreException
                ? error.message
                : error is FileSystemException
                ? '无法保存离线文件，请检查存储空间和目录权限后重试'
                : '下载失败，请检查网络后重试',
            clearError: paused || cancelled || interrupted,
          );
          try {
            await _persist();
          } catch (_) {
            // Storage failure is already visible on the entry. No raw path,
            // signed URL, headers or credential-bearing exception is surfaced.
          }
          try {
            await _serializeStorage(_scanStorage);
          } on FileSystemException {
            // A failed refresh must not fail the worker itself or strand the
            // remaining queue. Every later admission/writer scans again before
            // making a storage decision; keep the last conservative snapshot.
          }
          _notify();
        }
      } finally {
        run.cancel();
        if (identical(_active, run)) _active = null;
        await run.close();
        run.done.complete();
      }
    }
  }

  bool _sameSession(_DownloadRun run) =>
      run.account == _accountId() &&
      run.epoch == _sessionEpoch() &&
      _generationMatches(run.authorizationGeneration) &&
      _entries[run.id]?.authorizationGeneration == run.authorizationGeneration;

  void _checkRun(_DownloadRun run) {
    if (_closed ||
        !_hasExecutionPermit ||
        (_entries[run.id] == null ||
            !_hasEntryExecutionPermit(_entries[run.id]!)) ||
        run.isCancelled ||
        _entries[run.id]?.intentRevision != run.intentRevision ||
        _entries[run.id]?.executionAttempt != run.executionAttempt ||
        _entries[run.id]?.intent != OfflineDownloadIntent.running ||
        !_sameSession(run)) {
      run.cancel();
      throw const _DownloadCancelled();
    }
  }

  Future<void> _download(OfflineDownload original, _DownloadRun run) async {
    await _checkDestinationAvailable();
    _checkRun(run);
    final partial = _partial(original);
    var digest = _DigestSink();
    var hasher = sha1.startChunkedConversion(digest);
    var hashClosed = false;
    final prefix = <int>[];
    void checksum(List<int> chunk) {
      hasher.add(chunk);
      if (prefix.length < 512) prefix.addAll(chunk.take(512 - prefix.length));
    }

    void resetChecksum() {
      if (!hashClosed) hasher.close();
      digest = _DigestSink();
      hasher = sha1.startChunkedConversion(digest);
      hashClosed = false;
      prefix.clear();
    }

    var preserve = true;
    var promoted = false;
    var preparedDurable = false;
    var authRefreshed = false;
    var forceRefresh = false;
    PlaybackSource? cachedSource;
    var rangeReset = false;
    var rangeSegments = 0;
    try {
      _checkRun(run);
      await partial.restore(
        checkCurrent: () => _checkRun(run),
        onPrefixBytes: checksum,
      );
      _checkRun(run);
      // If the last attempt wrote the entire representation but failed before
      // verification/promotion, reuse it without downloading it a second time.
      if (partial.receivedBytes == 0 ||
          partial.totalBytes == 0 ||
          partial.receivedBytes != partial.totalBytes) {
        while (true) {
          final PlaybackSource source =
              cachedSource ??
              await run.race<PlaybackSource>(
                _trackedResolveSource(original.track, forceRefresh),
                timeout: networkTimeout,
              );
          cachedSource = source;
          _checkRun(run);
          if (source.uri.scheme != 'https' && source.uri.scheme != 'http') {
            throw const _DownloadFailure('下载地址无效，请重新同步曲库后重试');
          }
          final offset = partial.receivedBytes;
          final client = _clientFactory();
          run.client = client;
          final request = http.AbortableRequest(
            'GET',
            source.uri,
            abortTrigger: run.cancelled.future,
          )..headers.addAll(source.headers);
          // Transport-specific resume headers must never come from stale URL
          // metadata. Identity encoding makes byte offsets representation-safe.
          request.headers.remove('Range');
          request.headers.remove('If-Range');
          request.headers['Accept-Encoding'] = 'identity';
          if (offset > 0) {
            request.headers['Range'] = 'bytes=$offset-';
            if (partial.validator != null) {
              request.headers['If-Range'] = partial.validator!.ifRange;
            }
          }
          try {
            final response = await run.race(
              client.send(request),
              timeout: networkTimeout,
            );
            _checkRun(run);
            if (response.statusCode == 401 || response.statusCode == 403) {
              if (!authRefreshed) {
                authRefreshed = true;
                forceRefresh = true;
                cachedSource = null;
                continue;
              }
              throw const _DownloadFailure('下载授权已失效，请重新连接 115 后重试');
            }
            if (offset > 0 && response.statusCode == 416 && !rangeReset) {
              // The origin no longer accepts this representation/range. Reset
              // once, then request the complete representation with a fresh URL.
              rangeReset = true;
              forceRefresh = true;
              cachedSource = null;
              await partial.discard();
              resetChecksum();
              continue;
            }
            if (response.statusCode != 200 && response.statusCode != 206) {
              throw const _DownloadFailure('未收到完整音频，请重试');
            }
            final type = response.headers['content-type']?.toLowerCase() ?? '';
            final encoding =
                response.headers['content-encoding']?.toLowerCase() ?? '';
            if (type.startsWith('text/') ||
                type.contains('application/json') ||
                type.contains('text/xml') ||
                type.contains('multipart/byteranges') ||
                (encoding.isNotEmpty && encoding != 'identity')) {
              throw const _DownloadFailure('服务器返回了无效音频内容，请重试');
            }
            final declared = response.contentLength;
            final expected = original.track.fileSize;
            var append = false;
            int total;
            int? responseBytes;
            if (response.statusCode == 206) {
              final range = OfflineResponseRange.tryParse(
                response.headers['content-range'],
              );
              if (offset == 0 ||
                  range == null ||
                  range.start != offset ||
                  (declared != null && declared != range.length) ||
                  (expected > 0 && range.total != expected) ||
                  (partial.totalBytes > 0 &&
                      range.total != partial.totalBytes)) {
                throw const _DownloadFailure('服务器返回的续传范围不一致，请重试');
              }
              if (partial.validator != null &&
                  !partial.validator!.matches(response.headers)) {
                if (rangeReset) {
                  throw const _DownloadFailure('文件版本已改变，请重新同步后重试');
                }
                rangeReset = true;
                forceRefresh = true;
                cachedSource = null;
                await partial.discard();
                resetChecksum();
                continue;
              }
              append = true;
              total = range.total;
              responseBytes = range.length;
            } else {
              // If-Range mismatch or an origin without Range support returns
              // 200. Truncate before consuming the response, never append it.
              if (expected > 0 && declared != null && declared != expected) {
                throw const _DownloadFailure('文件大小与曲库记录不一致，请重新同步后重试');
              }
              total = expected > 0 ? expected : (declared ?? 0);
              responseBytes = declared;
              if (offset > 0) resetChecksum();
            }
            if (total > _maximumDownloadBytes) {
              throw const _DownloadFailure('单个离线文件上限为 16 GB');
            }
            await _serializeStorage(() async {
              await _scanStorage();
              _checkRun(run);
              final candidate = original.copyWith(
                status: OfflineDownloadStatus.downloading,
                receivedBytes: append ? partial.receivedBytes : 0,
                totalBytes: total,
                clearError: true,
              );
              _checkStorageBudget(
                storageCommittedBytes -
                    _reservedBytes(_entries[original.id]) +
                    _reservedBytes(candidate),
              );
              await partial.begin(
                total: total,
                entityValidator: OfflineResumeValidator.fromHeaders(
                  response.headers,
                ),
                append: append,
              );
              _ownedMediaBytes[partial.part.path] = partial.receivedBytes;
              _checkRun(run);
              _entries[original.id] = candidate;
            });
            _notify();
            var readBytes = 0;
            var lastNotification = DateTime.fromMillisecondsSinceEpoch(0);
            final iterator = StreamIterator(response.stream);
            try {
              while (await run.race(
                iterator.moveNext(),
                timeout: networkTimeout,
              )) {
                _checkRun(run);
                final chunk = iterator.current;
                final next = partial.receivedBytes + chunk.length;
                readBytes += chunk.length;
                if ((total > 0 && next > total) ||
                    (responseBytes != null && readBytes > responseBytes) ||
                    next > _maximumDownloadBytes) {
                  preserve = false;
                  throw const _DownloadFailure('下载数据超过文件大小，已停止下载');
                }
                checksum(chunk);
                await _serializeStorage(() async {
                  _checkRun(run);
                  // Count orphan media files too. Quota saves/reservations use
                  // this same gate, so no writer can cross a pending decrease.
                  if (_storageQuotaBytes != null) await _scanStorage();
                  _checkRun(run);
                  final oldSize = _ownedMediaBytes[partial.part.path] ?? 0;
                  if (oldSize != partial.receivedBytes) {
                    throw const FileSystemException('Offline partial changed');
                  }
                  final entry = _entries[original.id];
                  final after = oldSize + chunk.length;
                  final expectedSize = entry == null
                      ? 0
                      : entry.track.fileSize > 0
                      ? entry.track.fileSize
                      : entry.totalBytes;
                  _checkStorageBudget(
                    storageCommittedBytes +
                        chunk.length -
                        _reservedBytes(entry) +
                        (expectedSize > after ? expectedSize - after : 0) +
                        (usesExternalMediaStore &&
                                entry?.promotion?.mediaPublication == null
                            ? max(expectedSize, after)
                            : 0),
                  );
                  try {
                    await partial.append(
                      chunk,
                      checkCurrent: () => _checkRun(run),
                    );
                  } finally {
                    _ownedMediaBytes[partial.part.path] = partial.receivedBytes;
                  }
                });
                _checkRun(run);
                _entries[original.id] = original.copyWith(
                  status: OfflineDownloadStatus.downloading,
                  receivedBytes: partial.receivedBytes,
                  totalBytes: total,
                  clearError: true,
                );
                if (DateTime.now()
                        .difference(lastNotification)
                        .inMilliseconds >=
                    150) {
                  lastNotification = DateTime.now();
                  _notify();
                }
              }
            } finally {
              await iterator.cancel();
            }
            if ((responseBytes != null && readBytes != responseBytes) ||
                partial.receivedBytes == 0) {
              throw const _DownloadFailure('下载未完成，已保留可续传数据，请重试');
            }
            if (total > 0 && partial.receivedBytes != total) {
              if (append && ++rangeSegments <= 1024) {
                await partial.checkpoint();
                continue;
              }
              throw const _DownloadFailure('下载未完成，已保留可续传数据，请重试');
            }
            break;
          } finally {
            client.close();
            run.client = null;
          }
        }
      }
      _checkRun(run);
      _entries[original.id] = original.copyWith(
        status: OfflineDownloadStatus.verifying,
        receivedBytes: partial.receivedBytes,
        totalBytes: partial.totalBytes,
        clearError: true,
      );
      _notify();
      hasher.close();
      hashClosed = true;
      final leadingText = utf8
          .decode(prefix, allowMalformed: true)
          .trimLeft()
          .toLowerCase();
      if (leadingText.startsWith('<html') ||
          leadingText.startsWith('<!doctype html') ||
          leadingText.startsWith('<?xml') ||
          leadingText.startsWith('{"state":') ||
          leadingText.startsWith('{"code":')) {
        preserve = false;
        throw const _DownloadFailure('服务器返回了无效音频内容，请重试');
      }
      final expectedHash = original.track.sha1.trim().toLowerCase();
      if (expectedHash.isNotEmpty &&
          (!_sha1Pattern.hasMatch(expectedHash) ||
              expectedHash != digest.value?.toString())) {
        preserve = false;
        throw const _DownloadFailure('SHA-1 校验失败，请重新下载');
      }
      partial.totalBytes = partial.receivedBytes;
      await partial.finish();
      _checkRun(run);
      final promotion = OfflinePromotion(
        attempt: _promotionAttempt(),
        size: partial.receivedBytes,
        sha1: digest.value!.toString(),
      );
      final prepared = _entries[original.id]!.copyWith(promotion: promotion);
      _entries[original.id] = prepared;
      try {
        // This acknowledged write must precede rename. A crash on either side
        // now leaves enough relative metadata to rehash and finish locally.
        await _persist();
        preparedDurable = true;
      } catch (_) {
        final current = _entries[original.id];
        if (identical(current?.promotion, promotion)) {
          _entries[original.id] = current!.copyWith(clearPromotion: true);
        }
        rethrow;
      }
      _checkRun(run);
      if (await _publishExternalMedia(
        prepared,
        partial.part,
        promotion,
        run: run,
        checkCurrent: () => _checkRun(run),
      )) {
        promoted = true;
        return;
      }
      await _serializeStorage(() async {
        _checkRun(run);
        await partial.part.rename(original.filePath);
        _ownedMediaBytes.remove(partial.part.path);
        _ownedMediaBytes[original.filePath] = partial.receivedBytes;
        run.storagePromoted = true;
        promoted = true;
      });
      try {
        await partial.removeMetadata();
      } on FileSystemException {
        // A stale sidecar cannot expose an unverified copy and is cleaned at
        // startup. Do not lose a verified full file over metadata cleanup.
      }
      if (_closed || run.isCancelled || !_sameSession(run)) {
        final current = _entries[original.id];
        if (((current?.isPaused == true && run.pauseRequested) ||
                (current?.systemInterrupted == true && run.systemSuspended)) &&
            _sameSession(run)) {
          // Rename can finish after pause/system suspension withdrew the run.
          // Retain verified bytes without publishing until a fresh permission.
          _entries[original.id] = current!.copyWith(
            receivedBytes: partial.receivedBytes,
            totalBytes: partial.receivedBytes,
            contentSha1: digest.value!.toString(),
            clearPromotion: true,
          );
        } else {
          await _deleteIfPresent(File(original.filePath));
        }
        _checkRun(run);
      }
      await _publishComplete(
        original.copyWith(
          status: OfflineDownloadStatus.completed,
          receivedBytes: partial.receivedBytes,
          totalBytes: partial.receivedBytes,
          contentSha1: digest.value!.toString(),
          clearPromotion: true,
          clearError: true,
        ),
        run: run,
      );
    } finally {
      if (!hashClosed) hasher.close();
      if (!promoted && !preparedDurable) {
        try {
          await partial.close(preserve: preserve);
        } catch (_) {
          // A failed checkpoint is never trusted. Preserve the previous durable
          // prefix if readable; startup/retry discards uncheckpointed extras.
        }
      }
    }
  }

  Future<PlaybackSource> _trackedResolveSource(
    MusicTrack track,
    bool forceRefresh,
  ) {
    final settled = Completer<void>();
    final drain = settled.future;
    _sourceResolutions.add(drain);
    void finish() {
      _sourceResolutions.remove(drain);
      settled.complete();
    }

    final resolution = Future<PlaybackSource>.sync(
      () => _resolveSource(track, forceRefresh),
    );
    unawaited(
      resolution.then<void>(
        (_) => finish(),
        onError: (Object _, StackTrace _) => finish(),
      ),
    );
    return resolution;
  }

  Future<bool> _isVerifiedFile(OfflineDownload entry) async {
    final reference = entry.mediaReference;
    if (reference != null) {
      return (await _store(reference.descriptor)).verifyReference(reference);
    }
    try {
      final file = File(entry.filePath);
      return await file.length() == entry.receivedBytes &&
          await const LocalContentHasher().hashFile(file) == entry.contentSha1;
    } on FileSystemException catch (error) {
      if (_isMissingFileError(error)) return false;
      rethrow;
    }
  }

  Future<void> _publishComplete(
    OfflineDownload entry, {
    _DownloadRun? run,
    _ResumeSession? resumeSession,
  }) {
    final expected = _entries[entry.id];
    if (resumeSession?.deviceRepair == true) _deviceRepairIds.add(entry.id);
    final operation = _completionOperations
        .catchError((Object _) {})
        .then((_) async {
          _checkOpen();
          if (!_hasExecutionPermit ||
              (resumeSession?.deviceRepair != true &&
                  (expected == null || !_hasEntryExecutionPermit(expected)))) {
            if (expected != null &&
                resumeSession?.deviceRepair != true &&
                identical(_entries[entry.id], expected) &&
                (resumeSession == null ||
                    _matchesResumeSession(resumeSession)) &&
                (run == null || _sameSession(run))) {
              // The explicit user retry reached the publication gate after a
              // system stop. Retain that request for the next permit instead of
              // reporting a successful resume while leaving it user-paused.
              _entries[entry.id] = expected.copyWith(
                status: OfflineDownloadStatus.queued,
                systemInterrupted: true,
                clearError: true,
              );
              await _persist();
              _notify();
            }
            throw const _DownloadCancelled();
          }
          if (run != null) _checkRun(run);
          if (!identical(_entries[entry.id], expected)) {
            throw const _DownloadCancelled();
          }
          if (resumeSession != null && !_matchesResumeSession(resumeSession)) {
            // A catalog-only resume can wait behind another completion without an
            // active network run. It must still prove its captured account epoch.
            final current = _entries[entry.id];
            if (current != null && identical(current, expected)) {
              _entries[entry.id] = current.copyWith(
                status: OfflineDownloadStatus.cancelled,
                intent: OfflineDownloadIntent.cancelled,
                errorMessage: '账号状态已改变，下载已取消',
              );
              await _persist();
              _notify();
            }
            throw const _DownloadCancelled();
          }
          await _performPublishComplete(
            entry,
            run: run,
            resumeSession: resumeSession,
          );
        })
        .whenComplete(() => _deviceRepairIds.remove(entry.id));
    _completionOperations = operation;
    return operation;
  }

  Future<void> _performPublishComplete(
    OfflineDownload entry, {
    _DownloadRun? run,
    _ResumeSession? resumeSession,
  }) async {
    _pendingCompleteIds.add(entry.id);
    _entries[entry.id] = entry;
    try {
      await _persist();
      if (run != null) _checkRun(run);
      _checkOpen();
      if (!_hasExecutionPermit ||
          (resumeSession?.deviceRepair != true &&
              !_hasEntryExecutionPermit(entry))) {
        throw const _DownloadCancelled();
      }
      if (resumeSession != null && !_matchesResumeSession(resumeSession)) {
        throw const _DownloadCancelled();
      }
      if (!identical(_entries[entry.id], entry)) {
        throw const _DownloadCancelled();
      }
      await _syncCatalog(
        candidate: entry,
        session:
            resumeSession ??
            _ResumeSession(
              run!.account,
              run.epoch,
              run.authorizationGeneration,
            ),
      );
      if (run != null) _checkRun(run);
      _checkOpen();
      if (!_hasExecutionPermit ||
          (resumeSession?.deviceRepair != true &&
              !_hasEntryExecutionPermit(entry))) {
        throw const _DownloadCancelled();
      }
      if (resumeSession != null && !_matchesResumeSession(resumeSession)) {
        throw const _DownloadCancelled();
      }
      if (!identical(_entries[entry.id], entry)) {
        throw const _DownloadCancelled();
      }
    } catch (_) {
      final wasCancelled =
          _closed ||
          (run?.isCancelled ?? false) ||
          (resumeSession != null && !_matchesResumeSession(resumeSession)) ||
          !identical(_entries[entry.id], entry);
      if (identical(_entries[entry.id], entry)) {
        _entries[entry.id] = entry.copyWith(
          status: wasCancelled
              ? OfflineDownloadStatus.cancelled
              : OfflineDownloadStatus.failed,
          intent: wasCancelled
              ? OfflineDownloadIntent.cancelled
              : OfflineDownloadIntent.running,
          errorMessage: wasCancelled ? null : '离线目录保存失败，请重试',
          clearError: wasCancelled,
        );
      }
      _pendingCompleteIds.remove(entry.id);
      await _persist();
      try {
        await _syncCatalog();
      } catch (_) {
        // Keep the verified file for a catalog-only retry.
      }
      _notify();
      if (wasCancelled) {
        throw const _DownloadCancelled();
      }
      throw const _DownloadFailure('离线目录保存失败，请重试');
    }
    _pendingCompleteIds.remove(entry.id);
    _notify();
  }

  bool _matchesResumeSession(_ResumeSession session) =>
      !_closed &&
      (session.deviceRepair
          ? _authorizationGeneration == null &&
                session.account == _accountId() &&
                session.epoch == _sessionEpoch()
          : session.account != null &&
                _admissionSessionMatches(
                  session.account!,
                  session.epoch,
                  session.authorizationGeneration,
                ));

  Future<void> _syncCatalog({
    OfflineDownload? candidate,
    List<OfflineDownload> candidates = const [],
    _ResumeSession? session,
  }) {
    final publishable = {for (final entry in candidates) entry.id: entry};
    if (candidate != null) publishable[candidate.id] = candidate;
    final next = _catalog.catchError((Object _) {}).then((_) async {
      if (session != null && !_matchesResumeSession(session)) {
        throw const _DownloadCancelled();
      }
      // Keep stable repair placeholders for copies that were verified before.
      // Only explicit remove drops their rows and associated favorites/history.
      // Public completedTracks still contains playable completed entries only.
      final snapshot = [
        for (final entry in _entries.values)
          if (_sha1Pattern.hasMatch(entry.contentSha1) &&
              (!_pendingCompleteIds.contains(entry.id) ||
                  !entry.isComplete ||
                  identical(entry, publishable[entry.id])))
            entry.localTrack,
      ];
      await _onCompletedTracksChanged?.call(snapshot);
      if (session != null && !_matchesResumeSession(session)) {
        throw const _DownloadCancelled();
      }
    });
    _catalog = next;
    return next;
  }

  Future<void> _persist({
    int? acknowledgeSchedule,
    Iterable<OfflineDownload> admit = const [],
  }) {
    if (!_lockHeld) {
      throw StateError('离线目录当前不可用');
    }
    final admitted = {
      for (final entry in admit) entry.id: entry.intentRevision,
    };
    final next = _persistence.catchError((Object _) {}).then((_) async {
      // Build under the actual persistence gate. An unrelated progress/ACK
      // write must not commit an admission which has not reached its own gate;
      // nor may an old captured payload overwrite a newer accepted intent.
      final records = <OfflineDownload>[];
      for (final entry in _entries.values) {
        final pending = _pendingAdmissions[entry.id];
        if (pending != null &&
            pending.entry.intentRevision == entry.intentRevision &&
            admitted[entry.id] != entry.intentRevision) {
          final previous = pending.previous;
          if (previous != null) records.add(previous);
        } else {
          records.add(entry);
        }
      }
      final key = _schedulingKey(records);
      if (key != _scheduleKey) {
        if (_scheduleRevision >= OfflineScheduleSnapshot.maximumCounter) {
          throw StateError('下载调度版本已达上限，请备份后重建离线目录');
        }
        _scheduleRevision++;
        _scheduleKey = key;
      }
      if (acknowledgeSchedule != null &&
          acknowledgeSchedule > _scheduleAcknowledgedRevision) {
        _scheduleAcknowledgedRevision = acknowledgeSchedule;
      }
      final snapshot = _scheduleSnapshot(records, _scheduleRevision);
      final acknowledged = _scheduleAcknowledgedRevision;
      final payload = _manifestPayload(records);
      final temporary = File('${_manifest.path}.tmp');
      await temporary.writeAsString(payload, flush: true);
      await temporary.rename(_manifest.path);
      _committedSchedule = snapshot;
      _committedScheduleAcknowledgement = acknowledged;
      for (final entry in records) {
        if (admitted[entry.id] == entry.intentRevision &&
            _pendingAdmissions[entry.id]?.entry.intentRevision ==
                entry.intentRevision) {
          _pendingAdmissions.remove(entry.id);
        }
      }
    });
    _persistence = next;
    return next;
  }

  String _manifestPayload(
    Iterable<OfflineDownload> records, {
    bool reserveCompletion = false,
  }) {
    if (records.length > _maximumEntries) {
      throw StateError('离线任务目录已达容量上限，请先删除不再需要的任务');
    }
    final payload = jsonEncode({
      ..._manifestHeader(reserveCompletion: reserveCompletion),
      'entries': [
        for (final entry in records)
          {
            ..._encodeEntry(entry),
            if (reserveCompletion) ...{
              'authorizationGeneration':
                  OfflineDownload.maximumAuthorizationGeneration,
              'status': 'downloading',
              'systemInterrupted': true,
              'intent': 'cancelled',
              'intentRevision': OfflineScheduleSnapshot.maximumCounter,
              'queueOrdinal': OfflineScheduleSnapshot.maximumCounter,
              'executionAttempt': OfflineScheduleSnapshot.maximumCounter,
              'received': 1 << 44,
              'total': 1 << 44,
              'sha1': 'f' * 40,
              'promotion': {
                'version': entry.promotion?.mediaPublication == null ? 1 : 2,
                'attempt': 'f' * 32,
                'size': 1 << 44,
                'sha1': 'f' * 40,
                if (entry.promotion?.mediaPublication != null)
                  'mediaPublication': entry.promotion!.mediaPublication!
                      .toJson(),
              },
            },
          },
      ],
    });
    if (utf8.encode(payload).length + _mediaManifestReservedBytes >
        _maximumManifestBytes) {
      throw StateError('离线任务目录已达容量上限，请先删除不再需要的任务');
    }
    return payload;
  }

  Map<String, Object?> _manifestHeader({bool reserveCompletion = false}) => {
    'version':
        usesExternalMediaStore ||
            _entries.values.any(
              (e) =>
                  e.mediaReference != null ||
                  e.promotion?.mediaPublication != null ||
                  e.retainedMediaPromotions.isNotEmpty,
            )
        ? 3
        : 2,
    'intentCounter': reserveCompletion
        ? OfflineScheduleSnapshot.maximumCounter
        : _intentCounter,
    'executionCounter': reserveCompletion
        ? OfflineScheduleSnapshot.maximumCounter
        : _executionCounter,
    'scheduleRevision': reserveCompletion
        ? OfflineScheduleSnapshot.maximumCounter
        : _scheduleRevision,
    'scheduleAcknowledgedRevision': reserveCompletion
        ? OfflineScheduleSnapshot.maximumCounter
        : _scheduleAcknowledgedRevision,
  };

  int get _reservedManifestHeaderBytes => utf8
      .encode(
        jsonEncode({
          ..._manifestHeader(reserveCompletion: true),
          'entries': [],
        }),
      )
      .length;

  int _reservedEntryBytes(OfflineDownload entry) => utf8
      .encode(
        jsonEncode({
          ..._encodeEntry(entry),
          'authorizationGeneration':
              OfflineDownload.maximumAuthorizationGeneration,
          'status': 'downloading',
          'systemInterrupted': true,
          'intent': 'cancelled',
          'intentRevision': OfflineScheduleSnapshot.maximumCounter,
          'queueOrdinal': OfflineScheduleSnapshot.maximumCounter,
          'executionAttempt': OfflineScheduleSnapshot.maximumCounter,
          'received': 1 << 44,
          'total': 1 << 44,
          'sha1': 'f' * 40,
          'promotion': {
            'version': entry.promotion?.mediaPublication == null ? 1 : 2,
            'attempt': 'f' * 32,
            'size': 1 << 44,
            'sha1': 'f' * 40,
            if (entry.promotion?.mediaPublication != null)
              'mediaPublication': entry.promotion!.mediaPublication!.toJson(),
          },
        }),
      )
      .length;

  Map<String, Object?> _encodeEntry(OfflineDownload entry) => {
    'id': entry.id,
    'account': entry.accountId,
    if (entry.authorizationGeneration != null)
      'authorizationGeneration': entry.authorizationGeneration,
    'status': entry.status.name,
    'intent': entry.intent.name,
    'intentRevision': entry.intentRevision,
    'queueOrdinal': entry.queueOrdinal,
    'executionAttempt': entry.executionAttempt,
    if (entry.systemInterrupted) 'systemInterrupted': true,
    'received': entry.receivedBytes,
    'total': entry.totalBytes,
    'sha1': entry.contentSha1,
    if (entry.promotion != null) 'promotion': entry.promotion!.encode(),
    if (entry.mediaReference != null)
      'mediaReference': entry.mediaReference!.toJson(),
    if (entry.retainedMediaPromotions.isNotEmpty)
      'retainedMediaPromotions': [
        for (final value in entry.retainedMediaPromotions) value.encode(),
      ],
    // Errors are transient UI messages. Restart restores a fixed safe message,
    // so failures never increase the manifest's reserved size.
    'track': {
      'id': entry.track.id,
      'sourceId': entry.track.sourceId,
      'title': entry.track.title,
      'artist': entry.track.artist,
      'album': entry.track.album,
      if (entry.track.albumArtist.isNotEmpty)
        'albumArtist': entry.track.albumArtist,
      if (entry.track.genre.isNotEmpty) 'genre': entry.track.genre,
      if (entry.track.year != 0) 'year': entry.track.year,
      if (entry.track.trackNumber != 0) 'trackNumber': entry.track.trackNumber,
      if (entry.track.discNumber != 0) 'discNumber': entry.track.discNumber,
      if (entry.track.duration != null)
        'durationMs': entry.track.duration!.inMilliseconds,
      if (entry.track.fileName.isNotEmpty) 'fileName': entry.track.fileName,
      'extension': entry.track.extension,
      'fileSize': entry.track.fileSize,
      if (entry.track.sha1.isNotEmpty) 'sha1': entry.track.sha1,
      if (entry.track.modifiedAt != 0) 'modifiedAt': entry.track.modifiedAt,
      if (entry.track.bitrate != 0) 'bitrate': entry.track.bitrate,
      if (entry.track.sampleRate != 0) 'sampleRate': entry.track.sampleRate,
      if (entry.track.channels != 0) 'channels': entry.track.channels,
      if (entry.track.lyrics.isNotEmpty) 'lyrics': entry.track.lyrics,
      if (entry.track.coverPath.isNotEmpty) 'coverPath': entry.track.coverPath,
      if (entry.track.metadataLoaded) 'metadataLoaded': true,
    },
  };

  OfflineDownload? _decodeEntry(
    Object? raw, {
    required bool legacy,
    bool mediaAllowed = false,
  }) {
    if (raw is! Map) return null;
    if (mediaAllowed &&
        !const {
          'id',
          'account',
          'authorizationGeneration',
          'status',
          'intent',
          'intentRevision',
          'queueOrdinal',
          'executionAttempt',
          'systemInterrupted',
          'received',
          'total',
          'sha1',
          'promotion',
          'mediaReference',
          'retainedMediaPromotions',
          'track',
        }.containsAll(raw.keys)) {
      return null;
    }
    if (raw.containsKey('systemInterrupted') &&
        (raw['systemInterrupted'] is! bool ||
            (raw['systemInterrupted'] == true && raw['status'] != 'queued'))) {
      return null;
    }
    if (!mediaAllowed &&
        (raw.containsKey('mediaReference') ||
            raw.containsKey('retainedMediaPromotions') ||
            (raw['promotion'] is Map &&
                (raw['promotion'] as Map)['version'] == 2))) {
      return null;
    }
    final id = raw['id'];
    final account = raw['account'];
    final authorizationGeneration = raw['authorizationGeneration'];
    final metadata = raw['track'];
    if (id is! String ||
        !_cacheIdPattern.hasMatch(id) ||
        account is! String ||
        account.isEmpty ||
        (authorizationGeneration != null &&
            (authorizationGeneration is! int ||
                authorizationGeneration <= 0 ||
                authorizationGeneration >
                    OfflineDownload.maximumAuthorizationGeneration)) ||
        metadata is! Map) {
      return null;
    }
    if (mediaAllowed) {
      for (final key in ['received', 'total']) {
        final value = raw[key];
        if (value is! int || value < 0 || value > _maximumDownloadBytes) {
          return null;
        }
      }
      if (raw['sha1'] is! String ||
          metadata['fileSize'] is! int ||
          !const {
            'id',
            'sourceId',
            'title',
            'artist',
            'album',
            'albumArtist',
            'genre',
            'year',
            'trackNumber',
            'discNumber',
            'durationMs',
            'fileName',
            'extension',
            'fileSize',
            'sha1',
            'modifiedAt',
            'bitrate',
            'sampleRate',
            'channels',
            'lyrics',
            'coverPath',
            'metadataLoaded',
          }.containsAll(metadata.keys)) {
        return null;
      }
    }
    String text(String key) =>
        metadata[key] is String ? metadata[key] as String : '';
    int number(String key) => metadata[key] is int ? metadata[key] as int : 0;
    final track = MusicTrack(
      id: text('id'),
      sourceId: text('sourceId'),
      sourceType: MusicSourceType.cloud115,
      title: text('title'),
      artist: text('artist'),
      album: text('album'),
      albumArtist: text('albumArtist'),
      genre: text('genre'),
      year: number('year'),
      trackNumber: number('trackNumber'),
      discNumber: number('discNumber'),
      duration: metadata['durationMs'] is int
          ? Duration(milliseconds: number('durationMs'))
          : null,
      fileName: text('fileName'),
      extension: text('extension'),
      fileSize: number('fileSize'),
      sha1: text('sha1'),
      modifiedAt: number('modifiedAt'),
      bitrate: number('bitrate'),
      sampleRate: number('sampleRate'),
      channels: number('channels'),
      lyrics: text('lyrics'),
      coverPath: text('coverPath'),
      metadataLoaded: metadata['metadataLoaded'] == true,
    );
    if (track.id.isEmpty || _identity(track, account) != id) return null;
    final status = OfflineDownloadStatus.values.firstWhere(
      (value) => value.name == raw['status'],
      orElse: () => OfflineDownloadStatus.failed,
    );
    if (!legacy &&
        !OfflineDownloadStatus.values.any(
          (value) => value.name == raw['status'],
        )) {
      return null;
    }
    var intent = switch (status) {
      OfflineDownloadStatus.paused => OfflineDownloadIntent.paused,
      OfflineDownloadStatus.cancelled => OfflineDownloadIntent.cancelled,
      _ => OfflineDownloadIntent.running,
    };
    var intentRevision = 0;
    var queueOrdinal = 0;
    var executionAttempt = 0;
    if (!legacy) {
      final parsedIntent = OfflineDownloadIntent.values
          .where((value) => value.name == raw['intent'])
          .firstOrNull;
      if (parsedIntent == null) return null;
      intent = parsedIntent;
      bool validCounter(Object? value) =>
          value is int &&
          value >= 0 &&
          value <= OfflineScheduleSnapshot.maximumCounter;
      if (!validCounter(raw['intentRevision']) ||
          !validCounter(raw['queueOrdinal']) ||
          !validCounter(raw['executionAttempt'])) {
        return null;
      }
      intentRevision = raw['intentRevision'] as int;
      queueOrdinal = raw['queueOrdinal'] as int;
      executionAttempt = raw['executionAttempt'] as int;
      final active =
          status == OfflineDownloadStatus.queued ||
          status == OfflineDownloadStatus.downloading ||
          status == OfflineDownloadStatus.verifying;
      if ((active &&
              (intent != OfflineDownloadIntent.running ||
                  intentRevision == 0 ||
                  queueOrdinal == 0)) ||
          (status == OfflineDownloadStatus.paused &&
              intent != OfflineDownloadIntent.paused) ||
          (status == OfflineDownloadStatus.cancelled &&
              intent != OfflineDownloadIntent.cancelled) ||
          queueOrdinal > intentRevision ||
          (intentRevision == 0 &&
              (queueOrdinal != 0 || executionAttempt != 0))) {
        return null;
      }
    }
    final reference = raw['mediaReference'] == null
        ? null
        : OfflineMediaReference.fromJson(raw['mediaReference']);
    final retainedRaw = raw['retainedMediaPromotions'] ?? const [];
    if (retainedRaw is! List || retainedRaw.length > 64) return null;
    final retained = <OfflinePromotion>[];
    for (final value in retainedRaw) {
      final item = OfflinePromotion.decode(
        value,
        expectedSize: track.fileSize,
        expectedSha1: track.sha1,
      );
      if (item?.mediaPublication == null) return null;
      retained.add(item!);
    }
    if (reference != null &&
        (reference.byteSize != raw['received'] ||
            reference.sha1 != raw['sha1'] ||
            (track.fileSize > 0 && reference.byteSize != track.fileSize) ||
            (track.sha1.trim().isNotEmpty &&
                reference.sha1 != track.sha1.trim().toLowerCase()))) {
      return null;
    }
    final promotion = OfflinePromotion.decode(
      raw['promotion'],
      expectedSize: track.fileSize,
      expectedSha1: track.sha1,
    );
    if (status == OfflineDownloadStatus.completed && promotion != null) {
      throw const FormatException('Completed entry still has a promotion');
    }
    if (status == OfflineDownloadStatus.completed &&
        (raw['sha1'] is! String ||
            !_sha1Pattern.hasMatch(raw['sha1'] as String))) {
      return null;
    }
    return OfflineDownload(
      id: id,
      accountId: account,
      authorizationGeneration: authorizationGeneration as int?,
      track: track,
      status: status,
      intent: intent,
      intentRevision: intentRevision,
      queueOrdinal: queueOrdinal,
      executionAttempt: executionAttempt,
      filePath: _filePath(id, track),
      receivedBytes: raw['received'] is int
          ? (raw['received'] as int).clamp(0, 1 << 44)
          : 0,
      totalBytes: raw['total'] is int
          ? (raw['total'] as int).clamp(0, 1 << 44)
          : 0,
      contentSha1: raw['sha1'] is String ? raw['sha1'] as String : '',
      promotion: promotion,
      mediaReference: reference,
      retainedMediaPromotions: List.unmodifiable(retained),
      systemInterrupted: raw['systemInterrupted'] == true,
      errorMessage: status == OfflineDownloadStatus.failed
          ? '上次下载未完成或文件不可用，请重试'
          : null,
    );
  }

  void _notify() {
    if (!_closed) notifyListeners();
  }

  void _checkOpen() {
    if (_closed) throw StateError('离线下载管理器已关闭');
  }

  Future<void> waitForIdle() async {
    await _admissionOperations;
    while (_worker != null) {
      await _worker;
    }
    await _pauseOperations;
    await _systemOperations;
    await _persistence;
  }

  Future<void> close() {
    final existing = _closing;
    if (existing != null) return existing;
    // A closed-state listener can request close again. It must join this same
    // drain rather than enter a second teardown before the first await.
    final completion = Completer<void>();
    _closing = completion.future;
    unawaited(
      _close().then<void>(
        (_) => completion.complete(),
        onError: (Object error, StackTrace stackTrace) {
          // Retain the directory lease if a native owner could not drain. A
          // later close joins that same owner's cleanup retry.
          if (_lockHeld) _closing = null;
          completion.completeError(error, stackTrace);
        },
      ),
    );
    return completion.future;
  }

  Future<void> _close() async {
    _closed = true;
    _connectionState = OfflineConnectionState.closed;
    _errorMessage = null;
    if (_foregroundResuming != null) {
      _executionGeneration++;
      _executionPermitted = false;
      _markSystemInterrupted();
    }
    _queue.clear();
    _active?.cancel();
    for (final entry in _entries.values.toList()) {
      if (!entry.isPaused &&
          !entry.systemInterrupted &&
          (entry.isActive || _pendingCompleteIds.contains(entry.id))) {
        _entries[entry.id] = entry.copyWith(
          status: OfflineDownloadStatus.cancelled,
          intent: OfflineDownloadIntent.cancelled,
          clearError: true,
        );
      }
    }
    try {
      notifyListeners();
      try {
        await _initializing;
      } catch (_) {
        // Initializing already reports its failure; close still releases all
        // resources and must not replay that error during application teardown.
      }
      await _worker;
      await _admissionOperations;
      await _systemOperations;
      await _completionOperations.catchError((Object _) {});
      await _catalog.catchError((Object _) {});
      await _storageOperations;
      await _pauseOperations;
      if (_lockHeld) await _persist();
    } finally {
      await _closeOfflineReadOwners();
      await mediaStores?.close();
      await _releaseDirectoryLock();
      super.dispose();
    }
  }

  Future<void> _releaseDirectoryLock() async {
    final lease = _directoryLease;
    _directoryLease = null;
    try {
      await lease?.release();
    } finally {
      _lockHeld = false;
    }
  }

  static Future<void> _deleteIfPresent(File file) async {
    try {
      await file.delete();
    } on FileSystemException catch (error) {
      if (!_isMissingFileError(error)) rethrow;
    }
  }

  static bool _isMissingFileError(FileSystemException error) =>
      error.osError?.errorCode == 2 ||
      (Platform.isWindows && error.osError?.errorCode == 3);
}

typedef _ForegroundExecutionRequest = ({
  int generation,
  String? account,
  int epoch,
  int? authorizationGeneration,
});

final class _BatchAdmission {
  const _BatchAdmission(this.entry, this.previous, {required this.repair});

  final OfflineDownload entry;
  final OfflineDownload? previous;
  final bool repair;
}

final class _ResumeSession {
  const _ResumeSession(
    String this.account,
    this.epoch,
    this.authorizationGeneration,
  ) : deviceRepair = false;
  const _ResumeSession.deviceRepair(this.account, this.epoch)
    : authorizationGeneration = null,
      deviceRepair = true;
  final String? account;
  final int epoch;
  final int? authorizationGeneration;
  final bool deviceRepair;
}

final class _DownloadRun {
  _DownloadRun(
    this.id,
    this.account,
    this.epoch,
    this.authorizationGeneration,
    this.intentRevision,
    this.executionAttempt,
  );
  final String id;
  final String account;
  final int epoch;
  final int? authorizationGeneration;
  final int intentRevision;
  final int executionAttempt;
  final cancelled = Completer<void>();
  final done = Completer<void>();
  final _cancellation = StreamController<void>.broadcast(sync: true);
  http.Client? client;
  bool storagePromoted = false;
  bool pauseRequested = false;
  bool systemSuspended = false;
  bool get isCancelled => cancelled.isCompleted;

  void pause() {
    pauseRequested = true;
    cancel();
  }

  void suspend() {
    systemSuspended = true;
    cancel();
  }

  void cancel() {
    if (!cancelled.isCompleted) {
      cancelled.complete();
      _cancellation.add(null);
    }
    client?.close();
    client = null;
  }

  /// Every operation owns one temporary cancellation listener and timer. Using
  /// Future.any with the same pending cancellation Future would retain one
  /// listener per chunk for the entire file and leave timeout timers on cancel.
  Future<T> race<T>(Future<T> work, {Duration? timeout}) {
    final result = Completer<T>();
    Timer? timer;
    StreamSubscription<void>? subscription;
    void cleanup() {
      timer?.cancel();
      unawaited(subscription?.cancel());
    }

    void succeed(T value) {
      if (result.isCompleted) return;
      cleanup();
      result.complete(value);
    }

    void fail(Object error, [StackTrace? stack]) {
      if (result.isCompleted) return;
      cleanup();
      result.completeError(error, stack);
    }

    if (isCancelled) {
      fail(const _DownloadCancelled());
    } else {
      subscription = _cancellation.stream.listen(
        (_) => fail(const _DownloadCancelled()),
      );
      if (timeout != null) {
        timer = Timer(
          timeout,
          () => fail(TimeoutException('Download operation timed out')),
        );
      }
    }
    // Consume even a late work failure after cancellation; no underlying future
    // is allowed to produce an unhandled error or a late state mutation.
    unawaited(work.then<void>(succeed, onError: fail));
    return result.future;
  }

  Future<void> close() async {
    cancel();
    await _cancellation.close();
  }
}

final class _DownloadFailure implements Exception {
  const _DownloadFailure(this.message);
  final String message;
}

final class _DownloadCancelled implements Exception {
  const _DownloadCancelled();
}

final class _DigestSink implements Sink<Digest> {
  Digest? value;
  @override
  void add(Digest data) => value = data;
  @override
  void close() {}
}
