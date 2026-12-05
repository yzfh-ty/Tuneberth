/// A durable request to make one admitted task runnable.
///
/// The account generation and task intent revision are fences, not permission
/// to perform network work. A system execution host must obtain a fresh permit
/// from the authoritative owner before starting a transfer.
final class OfflineScheduleTarget {
  OfflineScheduleTarget({
    required this.entryId,
    required this.intentRevision,
    required this.queueOrdinal,
    required this.accountId,
    required this.authorizationGeneration,
  }) {
    _checkText(entryId, 'entryId');
    _checkText(accountId, 'accountId');
    _checkCounter(intentRevision, 'intentRevision');
    _checkCounter(queueOrdinal, 'queueOrdinal');
    if (authorizationGeneration != null) {
      _checkCounter(authorizationGeneration!, 'authorizationGeneration');
    }
  }

  final String entryId;
  final int intentRevision;
  final int queueOrdinal;
  final String accountId;
  final int? authorizationGeneration;

  Map<String, Object?> toJson() => {
    'entryId': entryId,
    'intentRevision': intentRevision,
    'queueOrdinal': queueOrdinal,
    'accountId': accountId,
    'authorizationGeneration': authorizationGeneration,
  };

  factory OfflineScheduleTarget.fromJson(Object? value) {
    try {
      final record = _record(value, const {
        'entryId',
        'intentRevision',
        'queueOrdinal',
        'accountId',
        'authorizationGeneration',
      });
      return OfflineScheduleTarget(
        entryId: record['entryId'] as String,
        intentRevision: record['intentRevision'] as int,
        queueOrdinal: record['queueOrdinal'] as int,
        accountId: record['accountId'] as String,
        authorizationGeneration: record['authorizationGeneration'] as int?,
      );
    } on Object {
      throw const FormatException('Invalid offline schedule target');
    }
  }

  bool matches(OfflineScheduleTarget other) =>
      entryId == other.entryId &&
      intentRevision == other.intentRevision &&
      queueOrdinal == other.queueOrdinal &&
      accountId == other.accountId &&
      authorizationGeneration == other.authorizationGeneration;
}

/// The latest complete desired system schedule, persisted with task changes.
///
/// Empty targets explicitly withdraw every application-owned download job.
/// Replacing the same revision after a lost acknowledgement must be idempotent.
/// Revisions never reset when tasks are removed and later admitted again.
final class OfflineScheduleSnapshot {
  OfflineScheduleSnapshot({
    required this.revision,
    required Iterable<OfflineScheduleTarget> targets,
  }) : targets = _orderedTargets(targets) {
    _checkCounter(revision, 'revision');
  }

  static const maximumCounter = 9007199254740991;
  static const maximumTargets = 20000;

  final int revision;
  final List<OfflineScheduleTarget> targets;

  Map<String, Object?> toJson() => {
    'revision': revision,
    'targets': [for (final target in targets) target.toJson()],
  };

  factory OfflineScheduleSnapshot.fromJson(Object? value) {
    try {
      final record = _record(value, const {'revision', 'targets'});
      final targets = record['targets'] as List;
      if (targets.length > maximumTargets) {
        throw const FormatException('Too many offline schedule targets');
      }
      return OfflineScheduleSnapshot(
        revision: record['revision'] as int,
        targets: targets.map(OfflineScheduleTarget.fromJson),
      );
    } on Object {
      throw const FormatException('Invalid offline schedule snapshot');
    }
  }

  /// Compares the desired jobs independently of their delivery revision.
  bool hasSameTargets(OfflineScheduleSnapshot other) {
    if (targets.length != other.targets.length) return false;
    for (var index = 0; index < targets.length; index++) {
      if (!targets[index].matches(other.targets[index])) return false;
    }
    return true;
  }
}

/// The store must publish only durably committed snapshots. Acknowledging an
/// older revision must never discard a newer pending schedule.
abstract interface class OfflineScheduleStore {
  Future<OfflineScheduleSnapshot?> readPendingSchedule();
  Future<void> acknowledgeSchedule(int revision);
}

/// Idempotently replaces all application-owned download wakeups with this
/// complete snapshot. Returning confirms durable registration or withdrawal;
/// it neither starts a transfer nor grants a host execution permit.
///
/// An implementation must reject stale revisions and must ensure another wakeup
/// when new work arrives while the preceding host is finishing. Merely finding
/// an existing job (for example, KEEP) is insufficient acknowledgement.
abstract interface class OfflineDownloadScheduler {
  Future<void> replace(OfflineScheduleSnapshot snapshot);
}

List<OfflineScheduleTarget> _orderedTargets(
  Iterable<OfflineScheduleTarget> source,
) {
  final targets = <OfflineScheduleTarget>[];
  final identities = <String>{};
  final ordinals = <int>{};
  for (final target in source) {
    if (targets.length >= OfflineScheduleSnapshot.maximumTargets ||
        !identities.add(target.entryId) ||
        !ordinals.add(target.queueOrdinal)) {
      throw ArgumentError('Invalid or duplicate offline schedule target');
    }
    targets.add(target);
  }
  targets.sort((a, b) => a.queueOrdinal.compareTo(b.queueOrdinal));
  return List.unmodifiable(targets);
}

void _checkCounter(int value, String name) {
  if (value <= 0 || value > OfflineScheduleSnapshot.maximumCounter) {
    throw ArgumentError.value(value, name, 'Invalid schedule counter');
  }
}

void _checkText(String value, String name) {
  if (value.isEmpty ||
      value.length > 1024 ||
      value.codeUnits.any((unit) => unit < 32 || unit == 127)) {
    throw ArgumentError.value(value, name, 'Invalid schedule identity');
  }
}

Map _record(Object? value, Set<String> keys) {
  if (value is! Map ||
      value.length != keys.length ||
      !value.keys.every(keys.contains)) {
    throw const FormatException('Invalid offline schedule record');
  }
  return value;
}
