part of 'offline_download_manager.dart';

extension OfflineDownloadMediaStore on OfflineDownloadManager {
  bool get usesExternalMediaStore => mediaStores?.activeDescriptor != null;

  List<OfflinePromotion> _retainedForNewAdmission(OfflineDownload? entry) {
    final retained = <OfflinePromotion>[
      ...?entry?.retainedMediaPromotions,
      if (_allowsDirectRecovery && entry?.promotion?.mediaPublication != null)
        entry!.promotion!,
    ];
    if (retained.length > 64) throw StateError('保留的媒体副本已达上限');
    return List.unmodifiable(retained);
  }

  OfflinePromotion _referencePromotion(OfflineMediaReference reference) =>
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
      );

  Future<void> _cleanupCompletedStaging(OfflineDownload? entry) async {
    if (entry == null || !entry.isComplete || entry.mediaReference == null) {
      return;
    }
    try {
      await _serializeStorage(() async {
        await _partial(entry).discard();
        await _scanStorage();
      });
    } on FileSystemException {
      await _scanStorage();
    }
  }

  int _externalMediaBytes(Iterable<OfflineDownload> entries) {
    final documents = <String, int>{};
    void publication(OfflinePromotion value) {
      final state = value.mediaPublication;
      if (state == null) return;
      final key =
          state.document?.documentUri ??
          'uncertain:${state.descriptor.storeId}:${state.creationId}';
      documents[key] = max(documents[key] ?? 0, value.size);
    }

    for (final entry in entries) {
      final reference = entry.mediaReference;
      if (reference != null) {
        documents[reference.document.documentUri] = max(
          documents[reference.document.documentUri] ?? 0,
          reference.byteSize,
        );
      }
      if (entry.promotion != null) publication(entry.promotion!);
      for (final retained in entry.retainedMediaPromotions) {
        publication(retained);
      }
    }
    return documents.values.fold(0, (sum, bytes) => sum + bytes);
  }

  Future<OfflineMediaStore> _store(OfflineMediaStoreDescriptor descriptor) {
    final router = mediaStores;
    if (router == null) {
      throw const OfflineMediaStoreException(OfflineMediaFailure.unavailable);
    }
    return router.resolve(descriptor);
  }

  Future<void> _checkDestinationAvailable() async {
    final descriptor = mediaStores?.activeDescriptor;
    if (descriptor == null) return;
    final status = await (await _store(descriptor)).health();
    if (!status.available) {
      throw const OfflineMediaStoreException(OfflineMediaFailure.unavailable);
    }
  }

  /// Preserve a native ACK even when a newer intent won during creation.
  Future<void> _checkpointMediaPromotion(
    OfflineDownload original,
    OfflinePromotion promotion,
  ) async {
    final current = _entries[original.id];
    if (current == null) {
      throw StateError('Media ownership lost its draining entry');
    }
    final publication = promotion.mediaPublication!;
    final active = current.promotion;
    if (active?.attempt == promotion.attempt &&
        active?.mediaPublication?.creationId == publication.creationId) {
      _entries[original.id] = current.copyWith(promotion: promotion);
    } else {
      final retained = [...current.retainedMediaPromotions];
      final index = retained.indexWhere(
        (value) =>
            value.mediaPublication?.creationId == publication.creationId &&
            value.mediaPublication?.descriptor == publication.descriptor,
      );
      if (index >= 0) {
        retained[index] = promotion;
      } else {
        retained.add(promotion);
      }
      if (retained.length > 64) throw StateError('待处理的目录写入记录过多，请先清理后重试');
      _entries[original.id] = current.copyWith(
        retainedMediaPromotions: List.unmodifiable(retained),
      );
    }
    await _persist();
  }

  Future<bool> _publishExternalMedia(
    OfflineDownload entry,
    File? body,
    OfflinePromotion promotion, {
    _DownloadRun? run,
    _ResumeSession? resumeSession,
    required void Function() checkCurrent,
  }) async {
    final descriptor = mediaStores?.activeDescriptor;
    if (descriptor == null) return false;
    final store = await _store(descriptor);
    checkCurrent();
    final status = await store.health();
    checkCurrent();
    if (!status.available) {
      throw const OfflineMediaStoreException(OfflineMediaFailure.unavailable);
    }
    var state = promotion.mediaPublication;
    // Persisted creating intents have unknown results. Explicit retry uses a
    // new identity and keeps the uncertain old allocation in its quota.
    final newCreation =
        state == null ||
        state.descriptor != descriptor ||
        state.document == null;
    if (newCreation) {
      if (body == null) {
        throw const OfflineMediaStoreException(OfflineMediaFailure.unavailable);
      }
      final current = _entries[entry.id]!;
      final retained = [...current.retainedMediaPromotions];
      if (state != null) retained.add(promotion);
      final previousReference = current.mediaReference;
      if (previousReference != null &&
          !retained.any(
            (value) =>
                value.mediaPublication?.document?.documentUri ==
                previousReference.document.documentUri,
          )) {
        retained.add(_referencePromotion(previousReference));
      }
      if (retained.length >= 64) throw StateError('待处理的目录写入记录过多，请先清理后重试');
      state = OfflineMediaPublication(
        descriptor: descriptor,
        creationId: OfflineDownloadManager._promotionAttempt(),
      );
      final creationId = state.creationId;
      promotion = OfflinePromotion(
        attempt: promotion.attempt,
        size: promotion.size,
        sha1: promotion.sha1,
        mediaPublication: state,
      );
      final candidate = current.copyWith(
        promotion: promotion,
        retainedMediaPromotions: List.unmodifiable(retained),
      );
      const manifestReservation = 256 * 1024;
      _mediaManifestReservedBytes += manifestReservation;
      var reserved = true;
      var creationInvoked = false;
      try {
        await _serializeStorage(() async {
          await _scanStorage();
          checkCurrent();
          final candidates = [
            ..._entries.values.where((value) => value.id != entry.id),
            candidate,
          ];
          _checkStorageBudget(_committedBytes(candidates));
          _manifestPayload(candidates, reserveCompletion: true);
          _entries[entry.id] = candidate;
          await _persist();
        });
        checkCurrent();
        creationInvoked = true;
        final document = await store.createDocument(
          creationId: state.creationId,
          extension:
              OfflineDownloadManager._extensionPattern.hasMatch(
                entry.track.extension.toLowerCase(),
              )
              ? entry.track.extension.toLowerCase()
              : 'audio',
          expectedBytes: promotion.size,
          expectedSha1: promotion.sha1,
        );
        state = state.copyWith(
          phase: OfflineMediaPublicationPhase.created,
          document: document,
        );
        promotion = promotion.copyWith(mediaPublication: state);
        _mediaManifestReservedBytes -= manifestReservation;
        reserved = false;
        // Retain returned ownership before checking withdrawn account intent.
        await _checkpointMediaPromotion(entry, promotion);
      } finally {
        if (reserved) _mediaManifestReservedBytes -= manifestReservation;
        if (!creationInvoked) {
          final current = _entries[entry.id];
          if (current?.promotion?.mediaPublication?.creationId == creationId) {
            _entries[entry.id] = current!.copyWith(
              promotion: OfflinePromotion(
                attempt: promotion.attempt,
                size: promotion.size,
                sha1: promotion.sha1,
              ),
            );
            await _persist();
          }
        }
      }
      checkCurrent();
    }
    OfflineMediaReference? reference;
    if (!newCreation || state.phase == OfflineMediaPublicationPhase.verified) {
      try {
        reference = await store.verifyDocument(
          state.document!,
          expectedBytes: promotion.size,
          expectedSha1: promotion.sha1,
          checkCurrent: checkCurrent,
        );
      } on OfflineMediaStoreException catch (error) {
        if (error.failure != OfflineMediaFailure.invalidContent) rethrow;
      }
      checkCurrent();
    }
    if (reference == null) {
      if (body == null) {
        throw const OfflineMediaStoreException(
          OfflineMediaFailure.invalidContent,
          '离线音频校验失败，原恢复文件已不存在，请重新下载',
        );
      }
      state = state.copyWith(phase: OfflineMediaPublicationPhase.copying);
      promotion = promotion.copyWith(mediaPublication: state);
      await _checkpointMediaPromotion(entry, promotion);
      checkCurrent();
      await store.copyVerifiedBody(
        body,
        state.document!,
        expectedBytes: promotion.size,
        expectedSha1: promotion.sha1,
        checkCurrent: checkCurrent,
      );
      checkCurrent();
      reference = await store.verifyDocument(
        state.document!,
        expectedBytes: promotion.size,
        expectedSha1: promotion.sha1,
        checkCurrent: checkCurrent,
      );
      checkCurrent();
    }
    state = state.copyWith(
      phase: OfflineMediaPublicationPhase.verified,
      copiedBytes: promotion.size,
    );
    promotion = promotion.copyWith(mediaPublication: state);
    await _checkpointMediaPromotion(entry, promotion);
    checkCurrent();
    var current = _entries[entry.id]!;
    current = current.copyWith(
      mediaReference: reference,
      contentSha1: promotion.sha1,
      receivedBytes: promotion.size,
      totalBytes: promotion.size,
    );
    _entries[entry.id] = current;
    await _persist();
    checkCurrent();
    final completed = current.copyWith(
      status: OfflineDownloadStatus.completed,
      clearPromotion: true,
      clearError: true,
    );
    await _publishComplete(completed, run: run, resumeSession: resumeSession);
    try {
      await _serializeStorage(() async {
        if (body != null) await OfflineDownloadManager._deleteIfPresent(body);
        await _partial(completed).discard();
        await OfflineDownloadManager._deleteIfPresent(File(completed.filePath));
        await _scanStorage();
      });
    } on FileSystemException {
      // A completed reference survives private cleanup failure; its remaining
      // private bytes remain counted until a successful later observation.
      await _scanStorage();
    }
    return true;
  }

  Future<void> _removeExternalMedia(OfflineDownload entry) async {
    final owned =
        <String, (OfflineMediaStoreDescriptor, OfflineNativeDocument)>{};
    final reference = entry.mediaReference;
    if (reference != null) {
      owned[reference.document.documentUri] = (
        reference.descriptor,
        reference.document,
      );
    }
    final publications = [
      if (entry.promotion != null) entry.promotion!,
      ...entry.retainedMediaPromotions,
    ];
    if (publications.any(
      (value) =>
          value.mediaPublication?.document == null &&
          value.mediaPublication != null,
    )) {
      throw StateError('目录创建结果尚未确认，已保留记录，请恢复目录后重试');
    }
    for (final promotion in publications) {
      final publication = promotion.mediaPublication;
      final document = publication?.document;
      if (publication != null && document != null) {
        owned[document.documentUri] = (publication.descriptor, document);
      }
    }
    // A reauthorized completed reference takes precedence over retained
    // publication descriptors for the same physical document.
    if (reference != null) {
      owned[reference.document.documentUri] = (
        reference.descriptor,
        reference.document,
      );
    }
    for (final pair in owned.values) {
      await (await _store(pair.$1)).removeDocument(pair.$2);
    }
  }
}
