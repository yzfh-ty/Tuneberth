part of 'offline_download_manager.dart';

extension _OfflineDownloadContentVerification on OfflineDownloadManager {
  Future<void> _closeOfflineReadOwners() async {
    Object? failure;
    for (final owner in _offlineReadOwners.toList()) {
      try {
        await owner.close();
        _offlineReadOwners.remove(owner);
      } catch (error) {
        failure ??= error;
      }
    }
    if (failure != null) {
      throw const MediaContentVerificationException(
        MediaContentVerificationFailure.unavailable,
      );
    }
  }

  Future<OfflineContentObservation> _verifyOfflineContent(
    MusicTrack selectedTarget,
    MediaContentFingerprint expected,
    bool Function()? isCancelled,
  ) {
    final settled = Completer<void>();
    _sourceResolutions.add(settled.future);
    return Future<OfflineContentObservation>.sync(() async {
          void check() {
            if (_closed) {
              throw const MediaContentVerificationException(
                MediaContentVerificationFailure.cancelled,
              );
            }
            final bool cancelled;
            try {
              cancelled = isCancelled?.call() ?? false;
            } catch (_) {
              throw const MediaContentVerificationException(
                MediaContentVerificationFailure.unavailable,
              );
            }
            if (_closed || cancelled) {
              throw const MediaContentVerificationException(
                MediaContentVerificationFailure.cancelled,
              );
            }
            if (_mediaMigrationBlocked) {
              throw const MediaContentVerificationException(
                MediaContentVerificationFailure.unavailable,
              );
            }
          }

          check();
          if (!selectedTarget.isOffline ||
              selectedTarget.isTemporary ||
              selectedTarget.needsRelink) {
            throw const MediaContentVerificationException(
              MediaContentVerificationFailure.invalidTarget,
            );
          }
          await initialize();
          check();
          return _serializeStorage(() async {
            check();
            final id = selectedTarget.id.replaceFirst('offline:', '');
            final entry = _entries[id];
            if (!isCompletedOfflineTarget(selectedTarget, entry) ||
                _pendingCompleteIds.contains(id) ||
                _pendingAdmissions.containsKey(id)) {
              throw const MediaContentVerificationException(
                MediaContentVerificationFailure.invalidTarget,
              );
            }
            if (entry!.contentSha1 != expected.sha1 ||
                entry.receivedBytes != expected.byteSize) {
              throw const MediaContentVerificationException(
                MediaContentVerificationFailure.contentMismatch,
              );
            }
            void current() {
              check();
              if (!identical(_entries[id], entry) ||
                  _pendingCompleteIds.contains(id)) {
                throw const MediaContentVerificationException(
                  MediaContentVerificationFailure.sourceChanged,
                );
              }
            }

            final reference = entry.mediaReference;
            Map<String, String> scope;
            if (reference == null) {
              final verifier = LocalMediaContentVerifier();
              _offlineReadOwners.add(verifier);
              VerifiedMediaContent? verified;
              try {
                verified = await verifier.verifyTarget(
                  entry.localTrack.copyWith(sourceType: MusicSourceType.local),
                  expected: expected,
                  isCancelled: () {
                    if (_closed) return true;
                    final requested = isCancelled?.call() ?? false;
                    return _closed || requested;
                  },
                );
                current();
                scope = {
                  ...verified.sourceScope,
                  'kind': 'offline-private',
                  'sourceType': MusicSourceType.offline.name,
                  'entryId': entry.id,
                  'uri': File(entry.filePath).uri.toString(),
                };
              } finally {
                await verified?.close();
                await verifier.close();
                _offlineReadOwners.remove(verifier);
              }
            } else {
              if (reference.sha1 != expected.sha1 ||
                  reference.byteSize != expected.byteSize) {
                throw const MediaContentVerificationException(
                  MediaContentVerificationFailure.contentMismatch,
                );
              }
              final store = await _store(reference.descriptor);
              current();
              Map<String, String> storeScope() =>
                  store is OfflineMediaStoreContentScope
                  ? Map.of(
                      (store as OfflineMediaStoreContentScope)
                          .contentVerificationScope,
                    )
                  : {
                      'treeUri': reference.descriptor.nativeStore!.treeUri,
                      'rootUri': reference.descriptor.nativeStore!.rootUri,
                      'markerUri': reference.descriptor.nativeStore!.markerUri,
                      'grantPersistedAtMillis': reference
                          .descriptor
                          .nativeStore!
                          .grantPersistedAtMillis
                          .toString(),
                    };
              final before = storeScope();
              if (!await store.verifyReference(
                reference,
                checkCurrent: current,
              )) {
                throw const MediaContentVerificationException(
                  MediaContentVerificationFailure.contentMismatch,
                );
              }
              current();
              final after = storeScope();
              if (before.length != after.length ||
                  before.entries.any(
                    (value) => after[value.key] != value.value,
                  )) {
                throw const MediaContentVerificationException(
                  MediaContentVerificationFailure.sourceChanged,
                );
              }
              scope = {
                ...after,
                'kind': 'offline-saf',
                'sourceType': MusicSourceType.offline.name,
                'trackId': selectedTarget.id,
                if (selectedTarget.sourceId.isNotEmpty)
                  'sourceId': selectedTarget.sourceId,
                'entryId': entry.id,
                'uri': reference.uri.toString(),
                'storeId': reference.descriptor.storeId,
                'storageGeneration': reference.descriptor.storageGeneration
                    .toString(),
                'documentId': reference.document.documentId,
                'creationId': reference.document.creationId,
                'ownershipProof': reference.document.ownershipProof,
              };
            }
            current();
            return OfflineContentObservation(
              trackId: selectedTarget.id,
              fingerprint: expected,
              sourceScope: scope,
            );
          });
        })
        .catchError((Object error, StackTrace stack) {
          if (error is MediaContentVerificationException) {
            Error.throwWithStackTrace(error, stack);
          }
          if (error is OfflineMediaStoreException &&
              error.failure == OfflineMediaFailure.cancelled) {
            throw const MediaContentVerificationException(
              MediaContentVerificationFailure.cancelled,
            );
          }
          throw const MediaContentVerificationException(
            MediaContentVerificationFailure.unavailable,
          );
        })
        .whenComplete(() {
          _sourceResolutions.remove(settled.future);
          settled.complete();
        });
  }
}
