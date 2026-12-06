part of 'android_owner_runtime.dart';

final class _MaintenanceAttempt {
  _MaintenanceAttempt(this.connectionId, this.nonce);
  final String connectionId;
  final String nonce;
  BackupRestoreMaintenanceLease? lease;
  Future<BackupRestoreMaintenanceLease>? acquisition;
  Future<Map<String, Object?>>? release;
  bool released = false;
}

extension _AndroidOwnerMaintenance on AndroidOwnerRuntime {
  Future<T> _runAccepted<T>(Future<T> Function() work) {
    // Install before active(true)'s first await. Maintenance control itself is
    // never included in the set it drains.
    final settled = Completer<void>();
    _acceptedOperations.add(settled.future);
    return _activity.run(work).whenComplete(() {
      _acceptedOperations.remove(settled.future);
      settled.complete();
    });
  }

  Future<void> _setMaintenanceGate({required bool blocked}) => _nativeScheduler
      .setMaintenanceGate(++_nativeGateGeneration, blocked: blocked);

  Future<void> _withdrawUnconfirmedOpen() async {
    _requiresBackupRecovery = true;
    // Native may have delivered a real host before this isolate saw the lost
    // open ACK. A retry must reconfirm that host's actual finish as well.
    _maintenanceNeedsDrain = true;
    final host = _host;
    final withdrawal = host != null
        ? _finishSystemHost(host)
        : _downloadsInitializationStarted
        ? downloads.suspendForSystem()
        : Future<void>.value();
    // Both sides must be withdrawn even when either acknowledgement fails.
    await Future.wait([_setMaintenanceGate(blocked: true), withdrawal]);
  }

  Future<BackupRestoreMaintenanceLease> _acquireBackupMaintenance(
    Map<String, Object?> payload,
    OwnerCallContext context,
  ) {
    if (payload.length != 1 ||
        payload['nonce'] is! String ||
        !RegExp(r'^[A-Za-z0-9_.:-]{1,128}$')
            .hasMatch(payload['nonce'] as String)) {
      return Future.error(const OwnerProtocolException());
    }
    final nonce = payload['nonce']! as String;
    var attempt = _maintenanceAttempt;
    if (attempt != null) {
      if (attempt.connectionId != context.connectionId ||
          attempt.nonce != nonce ||
          attempt.release != null ||
          attempt.released) {
        return Future.error(const OwnerUnavailableException());
      }
      final acquisition = attempt.acquisition;
      if (acquisition != null) return acquisition;
      final lease = attempt.lease;
      if (lease != null) return Future.value(lease);
    } else {
      attempt = _MaintenanceAttempt(context.connectionId, nonce);
      _maintenanceAttempt = attempt;
    }
    final current = attempt;
    // Synchronous admission/revocation precedes native activity and gate ACKs.
    // Accepted download handlers retain their old permit, so none can wait on
    // this operation while this operation is waiting for its complete receipt.
    final wasOpen = !_requiresBackupRecovery;
    _requiresBackupRecovery = true;
    _maintenanceNeedsDrain = _maintenanceNeedsDrain || wasOpen;
    final previousPermit = _permit;
    final suspension = _downloadsInitializationStarted && wasOpen
        ? downloads.suspendForSystem()
        : Future<void>.value();
    // A prior failed checkpoint has already revoked execution. Drain its
    // actual work, then require this suspension and the fresh final manager
    // confirmation to succeed; a terminal old failure must not poison retries.
    _permit = Future.wait([
      previousPermit.catchError((Object _) {}),
      suspension,
    ]).then<void>((_) {});
    unawaited(_permit.catchError((Object _) {}));
    final host = _host;
    if (host != null) {
      unawaited(_finishSystemHost(host).catchError((Object _) {}));
    }
    final completion = Completer<BackupRestoreMaintenanceLease>();
    current.acquisition = completion.future;
    unawaited(() async {
      try {
        final lease = await _activity.run(() async {
          await _setMaintenanceGate(blocked: true);
          final existing =
              (await database.getBackupRestoreMaintenance()).activeLease;
          if (existing != null &&
              existing.bootId == bootId &&
              existing.connectionId == current.connectionId &&
              existing.nonce == current.nonce) {
            return existing;
          }
          await _drainMaintenanceWriters();
          if (_closing) throw const OwnerUnavailableException();
          try {
            return await database.acquireBackupRestoreMaintenance(
              bootId: bootId,
              connectionId: current.connectionId,
              nonce: current.nonce,
            );
          } catch (_) {
            // A lost commit response must be confirmed by the exact durable
            // identity. Never allocate a replacement nonce or infer ownership
            // merely because the old boot differs.
            final lease =
                (await database.getBackupRestoreMaintenance()).activeLease;
            if (lease == null ||
                lease.bootId != bootId ||
                lease.connectionId != current.connectionId ||
                lease.nonce != current.nonce) {
              rethrow;
            }
            return lease;
          }
        });
        current.lease = lease;
        completion.complete(lease);
      } catch (error, stack) {
        // Keep the gate and attempt. A later explicit same-nonce call can
        // confirm an uncertain acquisition, without admitting ordinary work.
        completion.completeError(error, stack);
      } finally {
        if (identical(current.acquisition, completion.future)) {
          current.acquisition = null;
        }
      }
    }());
    return completion.future;
  }

  Future<void> _drainMaintenanceWriters({bool waitForRefresh = true}) async {
    while (true) {
      final accepted = _acceptedOperations.toList();
      final permit = _permit;
      final restoration = _restoration;
      final refresh = waitForRefresh ? _recoveryRefresh : null;
      final hosts = _hostTail;
      final schedules = _scheduleFlights.toList();
      await Future.wait(accepted);
      await restoration?.catchError((Object _) {});
      await refresh?.catchError((Object _) => false);
      await permit;
      // Failed host stops retain their exact native reference below. Settling
      // the old tail is not an acknowledgement that those references drained.
      await hosts.catchError((Object _) {});
      await Future.wait(schedules);
      final state = await database.getBackupRestoreMaintenance();
      if (state.blocked) {
        // A prior held/pending restore was already drained. Re-publishing its
        // catalog under the durable fence would turn recovery into an error.
        if (_maintenanceNeedsDrain) throw const OwnerUnavailableException();
      } else {
        await downloads.drainForMaintenance();
      }
      if (_host != null) throw const OwnerUnavailableException();
      // Only after a fresh physical writer/checkpoint drain may an uncertain
      // native finish be retried. finishHost is idempotent for this exact ID;
      // a lost ACK must never be treated as permission to leave it behind.
      final retainedStops = _hostStops.entries.toList();
      for (final stop in retainedStops) {
        await stop.value.catchError((Object _) {});
        if (!identical(_hostStops[stop.key], stop.value)) continue;
        final retry = _queueHost(() => _nativeScheduler.finish(stop.key));
        _trackHostStop(stop.key, retry);
        await retry;
      }
      if (_acceptedOperations.isEmpty &&
          _scheduleFlights.isEmpty &&
          _hostStops.isEmpty &&
          identical(permit, _permit) &&
          identical(restoration, _restoration) &&
          identical(hosts, _hostTail) &&
          (!waitForRefresh ||
              identical(refresh, _recoveryRefresh) ||
              _recoveryRefresh == null)) {
        _maintenanceNeedsDrain = false;
        return;
      }
    }
  }

  Future<Map<String, Object?>> _releaseBackupMaintenance(
    Map<String, Object?> payload,
    OwnerCallContext context,
  ) {
    if (payload.length != 1 || !payload.containsKey('lease')) {
      return Future.error(const OwnerProtocolException());
    }
    final BackupRestoreMaintenanceLease lease;
    try {
      lease = BackupRestoreMaintenanceLease.fromJson(payload['lease']);
    } catch (_) {
      return Future.error(const OwnerProtocolException());
    }
    final attempt = _maintenanceAttempt;
    if (lease.bootId != bootId || lease.connectionId != context.connectionId) {
      return Future.error(const OwnerUnavailableException());
    }
    if (attempt == null) {
      // Repeating a release after its reply was lost is status-only. Never
      // revoke an arbitrary durable lease without this runtime's held attempt.
      return _activity.run(_backupRecoveryStatus);
    }
    if (attempt.connectionId != context.connectionId ||
        attempt.nonce != lease.nonce ||
        attempt.lease != lease) {
      return Future.error(const OwnerUnavailableException());
    }
    return attempt.release ??= _activity.run(() async {
      try {
        if (_closing) throw const OwnerUnavailableException();
        // A previous open may have reached native even if its ACK was lost.
        // Every explicit retry reasserts the gate before rearming.
        await _setMaintenanceGate(blocked: true);
        if (_closing) throw const OwnerUnavailableException();
        await _releaseMaintenanceLease(lease);
        attempt.released = true;
        if (_closing) throw const OwnerUnavailableException();
        final state = await database.getBackupRestoreMaintenance();
        if (state.blocked || _closing) {
          _maintenanceAttempt = null;
          return await _backupRecoveryStatus();
        }
        // All ordinary callers are still blocked by this attempt. With the
        // durable fence gone, final catalog confirmation is legal again.
        if (_downloadsReady || _maintenanceNeedsDrain) {
          await _drainMaintenanceWriters();
        }
        if (_closing) throw const OwnerUnavailableException();
        _downloadsInitializationStarted = true;
        await downloads.initialize();
        _downloadsReady = true;
        if (_closing) throw const OwnerUnavailableException();
        await _installRepair();
        if (_closing) throw const OwnerUnavailableException();
        await _schedule(repair: true, recovering: true);
        if (_closing) throw const OwnerUnavailableException();
        final snapshot = await downloads.readCurrentSchedule();
        if (_closing) throw const OwnerUnavailableException();
        await _nativeScheduler.rearm(snapshot);
        if (_closing) throw const OwnerUnavailableException();
        // Native may pump after sending the ACK, before Dart receives it.
        // This attempt still fences ordinary RPCs through that delivery gap.
        _requiresBackupRecovery = false;
        try {
          await _setMaintenanceGate(blocked: false);
        } catch (_) {
          try {
            await _withdrawUnconfirmedOpen();
          } catch (_) {}
          rethrow;
        }
        if (_closing) throw const OwnerUnavailableException();
        _maintenanceNeedsDrain = false;
        _maintenanceAttempt = null;
        _downloadsChanged();
        startRestoration();
        return await _backupRecoveryStatus();
      } finally {
        attempt.release = null;
      }
    });
  }

  Future<void> _releaseMaintenanceLease(
    BackupRestoreMaintenanceLease lease,
  ) async {
    try {
      await database.releaseBackupRestoreMaintenance(lease);
    } catch (_) {
      if ((await database.getBackupRestoreMaintenance()).activeLease == lease) {
        rethrow;
      }
    }
  }

  /// Detach is a durable revocation, not proof that the UI SQLite queue drained.
  /// A late restore transaction must still validate the now-retired exact lease.
  Future<void> _detachMaintenanceConnection(String id) async {
    await server.detach(id);
    accountHandler.detach(id);
    await downloadHandler.detach(id);
    final attempt = _maintenanceAttempt;
    if (attempt == null || attempt.connectionId != id) return;
    try {
      await attempt.acquisition;
    } catch (_) {}
    final lease =
        attempt.lease ??
        (await database.getBackupRestoreMaintenance()).activeLease;
    if (lease != null &&
        lease.bootId == bootId &&
        lease.connectionId == id &&
        lease.nonce == attempt.nonce) {
      attempt.lease = lease;
      await _releaseBackupMaintenance(
        {'lease': lease.toJson()},
        OwnerCallContext(
          connectionId: id,
          requestId: 0,
          isCancelled: () => false,
          progress: (_) {},
        ),
      );
    } else {
      _maintenanceAttempt = null;
      // A failed final drain remains gated. Explicit refresh may retry it only
      // after the durable state is known clear; detach never guesses success.
    }
  }

  Future<void> _closeMaintenance() async {
    final attempt = _maintenanceAttempt;
    if (attempt == null) return;
    try {
      await attempt.acquisition;
    } catch (_) {}
    try {
      await attempt.release;
    } catch (_) {}
    final lease =
        attempt.lease ??
        (await database.getBackupRestoreMaintenance()).activeLease;
    if (lease != null &&
        lease.bootId == bootId &&
        lease.connectionId == attempt.connectionId &&
        lease.nonce == attempt.nonce) {
      await _releaseMaintenanceLease(lease);
    }
    _maintenanceAttempt = null;
  }
}
