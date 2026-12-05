import 'dart:convert';

import 'package:flutter/services.dart';

import '../../features/offline/domain/offline_schedule_outbox.dart';

/// Registration acknowledgement is independent of a JobService execution lease.
final class OwnerNativeScheduler implements OfflineDownloadScheduler {
  OwnerNativeScheduler({bool Function()? userInitiated})
    : _userInitiated = userInitiated ?? _background;
  final bool Function() _userInitiated;
  static bool _background() => false;
  static const channel = MethodChannel('tuneberth/owner_runtime');

  Future<void> installRepair() =>
      channel.invokeMethod<void>('installScheduleRepair');

  @override
  Future<void> replace(OfflineScheduleSnapshot snapshot) =>
      channel.invokeMethod<void>('replaceSchedule', {
        'snapshot': jsonEncode(snapshot.toJson()),
        // Native requires an actually visible Activity for UIDT. Background
        // reconciliation uses a constrained, interruptible network job.
        'userInitiated': _userInitiated(),
      });

  Future<void> finish(String hostId) =>
      channel.invokeMethod<void>('finishHost', hostId);
}
