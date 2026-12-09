part of 'offline_download_manager.dart';

final class OfflineMediaMigrationResult {
  const OfflineMediaMigrationResult({
    required this.beforeTracks,
    required this.afterTracks,
    required this.retainedSourceDescriptors,
    required this.activeDescriptor,
  });
  final List<MusicTrack> beforeTracks;
  final List<MusicTrack> afterTracks;
  final Set<OfflineMediaStoreDescriptor> retainedSourceDescriptors;
  final OfflineMediaStoreDescriptor? activeDescriptor;
}

/// Owner admission fencing is required around apply. This journal owns copied
/// target documents before changing any playable manager/catalog location.
final class AndroidOfflineMediaStoreCoordinator {
  AndroidOfflineMediaStoreCoordinator({required this.controlDirectory});
  final Directory controlDirectory;
  Future<OfflineMediaMigrationResult>? _applying;
  String? _applyingPlan;
  File get _journal =>
      File(p.join(controlDirectory.path, 'android-media-migration.json'));
  static final _planPattern = RegExp(r'^[a-f0-9]{32}$');
  static const _maximumJournalBytes = 64 * 1024 * 1024;

  Future<OfflineMediaMigrationResult> apply({
    required OfflineDownloadManager manager,
    required String planId,
    required OfflineMediaStoreDescriptor? targetDescriptor,
    required Future<void> Function(OfflineMediaStoreDescriptor?) commitActive,
    bool ownerDrained = false,
    Future<void> Function(List<MusicTrack> before, List<MusicTrack> after)?
    commitCatalog,
  }) {
    if (!_planPattern.hasMatch(planId)) {
      return Future.error(
        const FormatException('Invalid media migration identity'),
      );
    }
    targetDescriptor?.toJson();
    if (targetDescriptor != null &&
        targetDescriptor.kind != OfflineMediaStoreKind.androidSaf) {
      return Future.error(
        const FormatException(
          'Private media destinations use a null descriptor',
        ),
      );
    }
    final existing = _applying;
    if (existing != null) {
      return _applyingPlan == planId
          ? existing
          : Future.error(StateError('另一目录迁移仍在执行'));
    }
    final completion = Completer<OfflineMediaMigrationResult>();
    _applying = completion.future;
    _applyingPlan = planId;
    unawaited(() async {
      try {
        completion.complete(
          await _apply(
            manager,
            planId,
            targetDescriptor,
            commitActive,
            commitCatalog,
            ownerDrained,
          ),
        );
      } catch (error, stack) {
        completion.completeError(error, stack);
      } finally {
        _applying = null;
        _applyingPlan = null;
      }
    }());
    return completion.future;
  }

  bool _sameStore(
    OfflineMediaStoreDescriptor left,
    OfflineMediaStoreDescriptor right,
  ) {
    final a = left.nativeStore;
    final b = right.nativeStore;
    return a != null &&
        b != null &&
        a.storeId == b.storeId &&
        a.treeUri == b.treeUri &&
        a.rootUri == b.rootUri &&
        a.markerUri == b.markerUri;
  }

  Future<OfflineMediaMigrationResult> _apply(
    OfflineDownloadManager manager,
    String planId,
    OfflineMediaStoreDescriptor? target,
    Future<void> Function(OfflineMediaStoreDescriptor?) commitActive,
    Future<void> Function(List<MusicTrack>, List<MusicTrack>)? commitCatalog,
    bool ownerDrained,
  ) async {
    if (ownerDrained && manager._executionPermitted) {
      throw StateError('媒体迁移必须先撤回并排空下载执行许可');
    }
    manager._mediaMigrationBlocked = true;
    if (ownerDrained) {
      // The Owner already confirmed catalog/manifest before acquiring its SQL
      // maintenance lease. Repeating an ordinary catalog write would violate
      // that lease; still physically await every accepted internal tail.
      await manager._settleMaintenanceFixedPoint(allowHistoricalFailures: true);
    } else {
      await manager.drainForMaintenance();
    }
    await manager.initialize();
    manager._checkOpen();
    await controlDirectory.create(recursive: true);
    var state = await _read(manager);
    if (state != null && state.phase == 'committed' && state.planId != planId) {
      state = null;
    }
    if (state != null && (state.planId != planId || state.target != target)) {
      throw StateError('已有未完成的媒体迁移，请恢复同一迁移计划');
    }
    if (state == null) {
      state = _MediaMigrationJournal(
        planId: planId,
        target: target,
        source: List.unmodifiable(manager._entries.values),
        targets: {},
        publications: {},
        phase: 'prepared',
      );
      await _write(manager, state);
    }
    void current() {
      manager._checkOpen();
      if (!manager._mediaMigrationBlocked) throw StateError('目录迁移执行许可已失效');
    }

    final source = state.source;
    final beforeTracks = _catalogTracks(source);
    final retained = <OfflineMediaStoreDescriptor>{};
    for (final entry in source) {
      final ref = entry.mediaReference;
      if (ref != null &&
          (target == null || !_sameStore(ref.descriptor, target))) {
        retained.add(ref.descriptor);
      }
    }
    final store = target == null ? null : await manager._store(target);
    if (store != null && !(await store.health()).available) {
      throw const OfflineMediaStoreException(OfflineMediaFailure.unavailable);
    }
    current();
    // No public work can mutate this snapshot under Owner maintenance fencing.
    // A retry accepts either the source or the fully committed destination.
    final encodedCurrent = _snapshot(manager, manager._entries.values);
    final encodedSource = _snapshot(manager, source);
    final finalEntries = _destination(state, manager);
    if (encodedCurrent != encodedSource &&
        (state.targets.length !=
                source.where((entry) => entry.isComplete).length ||
            encodedCurrent != _snapshot(manager, finalEntries))) {
      throw StateError('离线任务已改变，迁移恢复快照不匹配');
    }
    if (state.phase == 'prepared' || state.phase == 'copying') {
      await manager._scanStorage();
      _reserve(manager, state);
      manager._checkStorageBudget(manager.storageCommittedBytes);
      for (final entry in source.where((value) => value.isComplete)) {
        current();
        final priorTarget = state.targets[entry.id];
        if (priorTarget != null) {
          if (!await manager._isVerifiedFile(priorTarget)) {
            throw const OfflineMediaStoreException(
              OfflineMediaFailure.invalidContent,
            );
          }
          current();
          continue;
        }
        final reference = entry.mediaReference;
        if (target != null &&
            reference != null &&
            _sameStore(reference.descriptor, target)) {
          // New grant / configuration generation binds only after full native
          // readback using the explicitly authorized new descriptor.
          final rebound = await store!.verifyDocument(
            reference.document,
            expectedBytes: reference.byteSize,
            expectedSha1: reference.sha1,
            checkCurrent: current,
          );
          state.targets[entry.id] = entry.copyWith(mediaReference: rebound);
          state.phase = 'copying';
          await _write(manager, state);
          continue;
        }
        if (!await manager._isVerifiedFile(entry)) {
          throw const OfflineMediaStoreException(
            OfflineMediaFailure.invalidContent,
          );
        }
        current();
        final staging = File(
          p.join(manager._directory.path, '${entry.id}.migration-$planId.part'),
        );
        File body;
        if (reference == null) {
          body = File(entry.filePath);
        } else {
          // An interrupted export is never resumed from size metadata. A
          // regular owned staging file is explicitly removed before retry.
          await _cleanStaging(staging);
          await (await manager._store(reference.descriptor))
              .exportVerifiedBody(reference, staging, checkCurrent: current);
          if (!await _verifyPrivate(
            staging,
            entry.receivedBytes,
            entry.contentSha1,
            current,
          )) {
            throw const OfflineMediaStoreException(
              OfflineMediaFailure.invalidContent,
            );
          }
          body = staging;
        }
        current();
        if (target == null) {
          final finalFile = File(entry.filePath);
          if (!p.equals(body.path, finalFile.path)) {
            final type = await FileSystemEntity.type(
              finalFile.path,
              followLinks: false,
            );
            if (type != FileSystemEntityType.notFound &&
                type != FileSystemEntityType.file) {
              throw const FileSystemException(
                'Invalid private migration target',
              );
            }
            // Source external ownership remains retained after replacement.
            await OfflineDownloadManager._deleteIfPresent(finalFile);
            await body.rename(finalFile.path);
          }
          state.targets[entry.id] = _retainingSource(
            entry,
            entry.copyWith(clearMediaReference: true),
            null,
          );
        } else {
          final attempts = state.publications.putIfAbsent(entry.id, () => []);
          var promotion = attempts.isEmpty ? null : attempts.last;
          if (promotion?.mediaPublication?.document == null) {
            if (attempts.length + entry.retainedMediaPromotions.length >= 63) {
              throw StateError('待处理的目录写入记录过多，请先清理后重试');
            }
            promotion = OfflinePromotion(
              attempt: OfflineDownloadManager._promotionAttempt(),
              size: entry.receivedBytes,
              sha1: entry.contentSha1,
              mediaPublication: OfflineMediaPublication(
                descriptor: target,
                creationId: OfflineDownloadManager._promotionAttempt(),
              ),
            );
            attempts.add(promotion);
            state.phase = 'copying';
            // The acknowledged native document appears in both the journal's
            // intent and the eventual entry. Reserve its bounded escaped wire
            // fields before allocation, while public admission remains closed.
            const referenceReserve = 512 * 1024;
            if (utf8.encode(jsonEncode(state.toJson(manager))).length +
                        referenceReserve >
                    _maximumJournalBytes ||
                utf8
                            .encode(
                              manager._manifestPayload(
                                _destination(state, manager),
                              ),
                            )
                            .length +
                        referenceReserve >
                    OfflineDownloadManager._maximumManifestBytes) {
              throw StateError('媒体迁移记录已达容量上限');
            }
            await manager._scanStorage();
            _reserve(manager, state);
            manager._checkStorageBudget(manager.storageCommittedBytes);
            await _write(manager, state);
            final document = await store!.createDocument(
              creationId: promotion.mediaPublication!.creationId,
              extension:
                  OfflineDownloadManager._extensionPattern.hasMatch(
                    entry.track.extension,
                  )
                  ? entry.track.extension
                  : 'audio',
              expectedBytes: promotion.size,
              expectedSha1: promotion.sha1,
            );
            promotion = promotion.copyWith(
              mediaPublication: promotion.mediaPublication!.copyWith(
                phase: OfflineMediaPublicationPhase.created,
                document: document,
              ),
            );
            attempts[attempts.length - 1] = promotion;
            // This journal ACK precedes any byte write into the new document.
            await _write(manager, state);
            current();
          }
          final document = promotion!.mediaPublication!.document!;
          OfflineMediaReference? verified;
          try {
            verified = await store!.verifyDocument(
              document,
              expectedBytes: promotion.size,
              expectedSha1: promotion.sha1,
              checkCurrent: current,
            );
          } on OfflineMediaStoreException catch (error) {
            if (error.failure != OfflineMediaFailure.invalidContent) rethrow;
          }
          if (verified == null) {
            await store!.copyVerifiedBody(
              body,
              document,
              expectedBytes: promotion.size,
              expectedSha1: promotion.sha1,
              checkCurrent: current,
            );
            verified = await store.verifyDocument(
              document,
              expectedBytes: promotion.size,
              expectedSha1: promotion.sha1,
              checkCurrent: current,
            );
          }
          attempts[attempts.length - 1] = promotion.copyWith(
            mediaPublication: promotion.mediaPublication!.copyWith(
              phase: OfflineMediaPublicationPhase.verified,
              copiedBytes: promotion.size,
            ),
          );
          final next = _retainingSource(
            entry,
            entry.copyWith(mediaReference: verified),
            target,
          );
          state.targets[entry.id] = next.copyWith(
            retainedMediaPromotions: List.unmodifiable([
              ...next.retainedMediaPromotions,
              ...attempts.take(attempts.length - 1),
            ]),
          );
        }
        current();
        state.phase = 'copying';
        await _write(manager, state);
        if (reference != null && target != null) await _cleanStaging(staging);
      }
      // Verify every target again before the all-entry reference transaction.
      for (final entry in state.targets.values) {
        if (!await manager._isVerifiedFile(entry)) {
          throw const OfflineMediaStoreException(
            OfflineMediaFailure.invalidContent,
          );
        }
        current();
      }
      final after = _destination(state, manager);
      manager._manifestPayload(after);
      state.phase = 'referencesIntent';
      await _write(manager, state);
    }
    final after = _destination(state, manager);
    if (state.phase == 'referencesIntent') {
      manager._entries
        ..clear()
        ..addEntries(after.map((entry) => MapEntry(entry.id, entry)));
      manager._mediaMigrationReservedBytes = 0;
      await manager._scanStorage();
      await manager._persist();
      state.phase = 'referencesCommitted';
      await _write(manager, state);
    }
    final afterTracks = _catalogTracks(after);
    if (state.phase == 'referencesCommitted') {
      if (commitCatalog != null) {
        await commitCatalog(beforeTracks, afterTracks);
      } else {
        await manager._syncCatalog();
      }
      state.phase = 'catalogCommitted';
      await _write(manager, state);
    }
    if (state.phase == 'catalogCommitted') {
      await commitActive(target);
      state.phase = 'activeCommitted';
      await _write(manager, state);
    }
    if (state.phase == 'activeCommitted') {
      await manager.mediaStores?.activate(target);
      state.phase = 'committed';
      await _write(manager, state);
    }
    // Retry after a lost final journal reply must still activate this router.
    await manager.mediaStores?.activate(target);
    manager._mediaMigrationReservedBytes = 0;
    manager._mediaMigrationBlocked = false;
    manager._notify();
    return OfflineMediaMigrationResult(
      beforeTracks: List.unmodifiable(beforeTracks),
      afterTracks: List.unmodifiable(afterTracks),
      retainedSourceDescriptors: Set.unmodifiable(retained),
      activeDescriptor: target,
    );
  }

  OfflineDownload _retainingSource(
    OfflineDownload source,
    OfflineDownload target,
    OfflineMediaStoreDescriptor? descriptor,
  ) {
    final reference = source.mediaReference;
    if (reference == null ||
        (descriptor != null && _sameStore(reference.descriptor, descriptor))) {
      return target;
    }
    final retained = [
      ...target.retainedMediaPromotions,
      OfflinePromotion(
        attempt: OfflineDownloadManager._promotionAttempt(),
        size: reference.byteSize,
        sha1: reference.sha1,
        mediaPublication: OfflineMediaPublication(
          descriptor: reference.descriptor,
          creationId: reference.document.creationId,
          phase: OfflineMediaPublicationPhase.verified,
          document: reference.document,
          copiedBytes: reference.byteSize,
        ),
      ),
    ];
    if (retained.length > 64) throw StateError('保留的媒体副本已达上限');
    return target.copyWith(
      retainedMediaPromotions: List.unmodifiable(retained),
    );
  }

  List<OfflineDownload> _destination(
    _MediaMigrationJournal state,
    OfflineDownloadManager manager,
  ) => [
    for (final source in state.source)
      state.targets[source.id] ?? manager._entries[source.id] ?? source,
  ];
  List<MusicTrack> _catalogTracks(Iterable<OfflineDownload> values) => [
    for (final entry in values)
      if (OfflineDownloadManager._sha1Pattern.hasMatch(entry.contentSha1))
        entry.localTrack,
  ];
  String _snapshot(
    OfflineDownloadManager manager,
    Iterable<OfflineDownload> values,
  ) {
    final sorted = values.toList()..sort((a, b) => a.id.compareTo(b.id));
    // Cold initialization can normalize interrupted execution and progress.
    // Durable intent, FIFO, authorization, location and ownership must match.
    return jsonEncode(
      sorted
          .map(
            (entry) => manager._encodeEntry(entry)
              ..remove('status')
              ..remove('systemInterrupted')
              ..remove('received')
              ..remove('total')
              ..remove('promotion'),
          )
          .toList(),
    );
  }

  void _reserve(OfflineDownloadManager manager, _MediaMigrationJournal state) {
    var reserved = 0;
    for (final entry in state.source.where((value) => value.isComplete)) {
      final reference = entry.mediaReference;
      final same =
          reference != null &&
          state.target != null &&
          _sameStore(reference.descriptor, state.target!);
      if (same) continue;
      if (state.target != null) {
        final attempts = state.publications[entry.id];
        reserved += entry.receivedBytes * max(1, attempts?.length ?? 0);
      } else {
        final stagingPath = p.join(
          manager._directory.path,
          '${entry.id}.migration-${state.planId}.part',
        );
        reserved += max(
          0,
          entry.receivedBytes -
              max(
                manager._ownedMediaBytes[entry.filePath] ?? 0,
                manager._ownedMediaBytes[stagingPath] ?? 0,
              ),
        );
      }
      if (state.target != null &&
          reference != null &&
          !state.targets.containsKey(entry.id)) {
        final path = p.join(
          manager._directory.path,
          '${entry.id}.migration-${state.planId}.part',
        );
        reserved += max(
          0,
          entry.receivedBytes - (manager._ownedMediaBytes[path] ?? 0),
        );
      }
    }
    manager._mediaMigrationReservedBytes = reserved;
  }

  Future<void> _cleanStaging(File file) async {
    final type = await FileSystemEntity.type(file.path, followLinks: false);
    if (type == FileSystemEntityType.notFound) return;
    if (type != FileSystemEntityType.file) {
      throw const FileSystemException('Invalid media migration staging');
    }
    await file.delete();
  }

  Future<bool> _verifyPrivate(
    File file,
    int size,
    String sha1,
    void Function() check,
  ) async {
    check();
    if (await FileSystemEntity.type(file.path, followLinks: false) !=
        FileSystemEntityType.file) {
      return false;
    }
    return await file.length() == size &&
        await const LocalContentHasher().hashFile(
              file,
              checkCancelled: check,
            ) ==
            sha1;
  }

  Future<_MediaMigrationJournal?> _read(OfflineDownloadManager manager) async {
    final type = await FileSystemEntity.type(_journal.path, followLinks: false);
    if (type == FileSystemEntityType.notFound) return null;
    if (type != FileSystemEntityType.file ||
        await _journal.length() > _maximumJournalBytes) {
      throw const FormatException('Invalid media migration journal');
    }
    return _MediaMigrationJournal.fromJson(
      jsonDecode(await _journal.readAsString()),
      manager,
    );
  }

  Future<void> _write(
    OfflineDownloadManager manager,
    _MediaMigrationJournal state,
  ) async {
    final json = state.toJson(manager);
    _MediaMigrationJournal.fromJson(json, manager);
    final encoded = jsonEncode(json);
    if (utf8.encode(encoded).length > _maximumJournalBytes) {
      throw StateError('媒体迁移记录已达容量上限');
    }
    final temporary = File('${_journal.path}.tmp');
    final type = await FileSystemEntity.type(
      temporary.path,
      followLinks: false,
    );
    if (type != FileSystemEntityType.notFound &&
        type != FileSystemEntityType.file) {
      throw const FormatException('Invalid media migration journal staging');
    }
    await temporary.writeAsString(encoded, flush: true);
    await temporary.rename(_journal.path);
  }
}

final class _MediaMigrationJournal {
  _MediaMigrationJournal({
    required this.planId,
    required this.target,
    required this.source,
    required this.targets,
    required this.publications,
    required this.phase,
  });
  final String planId;
  final OfflineMediaStoreDescriptor? target;
  final List<OfflineDownload> source;
  final Map<String, OfflineDownload> targets;
  final Map<String, List<OfflinePromotion>> publications;
  String phase;
  static const phases = {
    'prepared',
    'copying',
    'referencesIntent',
    'referencesCommitted',
    'catalogCommitted',
    'activeCommitted',
    'committed',
  };
  Map<String, Object?> toJson(OfflineDownloadManager manager) => {
    'version': 1,
    'planId': planId,
    'target': target?.toJson(),
    'phase': phase,
    'source': source.map(manager._encodeEntry).toList(),
    'targets': targets.values.map(manager._encodeEntry).toList(),
    'publications': {
      for (final pair in publications.entries)
        pair.key: pair.value.map((value) => value.encode()).toList(),
    },
  };
  static _MediaMigrationJournal fromJson(
    Object? raw,
    OfflineDownloadManager manager,
  ) {
    if (raw is! Map ||
        raw.length != 7 ||
        !const {
          'version',
          'planId',
          'target',
          'phase',
          'source',
          'targets',
          'publications',
        }.containsAll(raw.keys) ||
        raw['version'] is! int ||
        raw['version'] != 1 ||
        raw['planId'] is! String ||
        !AndroidOfflineMediaStoreCoordinator._planPattern.hasMatch(
          raw['planId'] as String,
        ) ||
        !phases.contains(raw['phase']) ||
        raw['source'] is! List ||
        raw['targets'] is! List ||
        raw['publications'] is! Map) {
      throw const FormatException('Invalid media migration journal');
    }
    List<OfflineDownload> entries(Object? values) {
      final result = <OfflineDownload>[];
      final ids = <String>{};
      if ((values as List).length > OfflineDownloadManager._maximumEntries) {
        throw const FormatException('Too many media migration entries');
      }
      for (final item in values) {
        final entry = manager._decodeEntry(
          item,
          legacy: false,
          mediaAllowed: true,
        );
        if (entry == null || !ids.add(entry.id)) {
          throw const FormatException('Invalid media migration entry');
        }
        result.add(entry);
      }
      return result;
    }

    final source = entries(raw['source']);
    final sources = {for (final entry in source) entry.id: entry};
    final targets = <String, OfflineDownload>{};
    final target = raw['target'] == null
        ? null
        : OfflineMediaStoreDescriptor.fromJson(raw['target']);
    if (target != null && target.kind != OfflineMediaStoreKind.androidSaf) {
      throw const FormatException('Invalid migration target kind');
    }
    for (final entry in entries(raw['targets'])) {
      final original = sources[entry.id];
      if (original == null ||
          !original.isComplete ||
          !entry.isComplete ||
          entry.contentSha1 != original.contentSha1 ||
          entry.receivedBytes != original.receivedBytes ||
          entry.mediaReference?.descriptor != target) {
        throw const FormatException('Invalid migration target entry');
      }
      targets[entry.id] = entry;
    }
    final publications = <String, List<OfflinePromotion>>{};
    final creations = <String>{};
    for (final pair in (raw['publications'] as Map).entries) {
      final original = sources[pair.key];
      if (pair.key is! String ||
          original == null ||
          !original.isComplete ||
          pair.value is! List ||
          (pair.value as List).length > 64 ||
          target == null) {
        throw const FormatException('Invalid migration publications');
      }
      final attempts = <OfflinePromotion>[];
      for (final item in pair.value as List) {
        final promotion = OfflinePromotion.decode(
          item,
          expectedSize: original.receivedBytes,
          expectedSha1: original.contentSha1,
        );
        if (promotion?.mediaPublication?.descriptor != target ||
            !creations.add(promotion!.mediaPublication!.creationId)) {
          throw const FormatException('Invalid migration publication identity');
        }
        attempts.add(promotion);
      }
      publications[pair.key as String] = attempts;
    }
    if (raw['phase'] != 'prepared' &&
        raw['phase'] != 'copying' &&
        targets.length != source.where((entry) => entry.isComplete).length) {
      throw const FormatException('Incomplete committed media migration');
    }
    return _MediaMigrationJournal(
      planId: raw['planId'] as String,
      target: target,
      source: List.unmodifiable(source),
      targets: targets,
      publications: publications,
      phase: raw['phase'] as String,
    );
  }
}
