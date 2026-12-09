import 'offline_media_store.dart';

enum AndroidOfflineStorageHealth {
  ready,
  unavailable,
  migrating,
  recoveryRequired,
}

const maximumAndroidStorageRetainedStores = 64;

void _fields(Map value, Set<String> keys) {
  if (value.length != keys.length || !keys.containsAll(value.keys)) {
    throw const FormatException('Invalid Android offline storage record');
  }
}

int _counter(Object? value) {
  if (value is! int || value <= 0 || value > maximumOfflineStorageGeneration) {
    throw const FormatException('Invalid storage revision');
  }
  return value;
}

String _identity(Object? value, {bool token = false}) {
  if (value is! String ||
      value.isEmpty ||
      value.length > 128 ||
      value.codeUnits.any((v) => v < 32 || v == 127) ||
      (token && !RegExp(r'^[a-f0-9]{32}$').hasMatch(value))) {
    throw const FormatException('Invalid storage identity');
  }
  return value;
}

OfflineMediaStoreDescriptor? _descriptor(Object? value) =>
    value == null ? null : OfflineMediaStoreDescriptor.fromJson(value);

/// A device-owned request. Null descriptors denote the private-file store;
/// no account identity, token, or download permission is part of this plan.
final class AndroidOfflineStoragePlan {
  const AndroidOfflineStoragePlan({
    required this.id,
    required this.source,
    required this.target,
    required this.targetGeneration,
  });
  final String id;
  final OfflineMediaStoreDescriptor? source;
  final OfflineMediaStoreDescriptor? target;
  final int targetGeneration;

  Map<String, Object?> toJson() {
    final value = <String, Object?>{
      'version': 1,
      'id': id,
      'source': source?.toJson(),
      'target': target?.toJson(),
      'targetGeneration': targetGeneration,
    };
    fromJson(value);
    return value;
  }

  static AndroidOfflineStoragePlan fromJson(Object? value) {
    if (value is! Map) throw const FormatException('Invalid storage plan');
    _fields(value, {'version', 'id', 'source', 'target', 'targetGeneration'});
    if (value['version'] is! int || value['version'] != 1) {
      throw const FormatException('Unsupported storage plan');
    }
    final source = _descriptor(value['source']);
    final target = _descriptor(value['target']);
    final generation = _counter(value['targetGeneration']);
    if ((target != null && target.storageGeneration != generation) ||
        (source != null && source.storageGeneration >= generation)) {
      throw const FormatException('Invalid storage plan generation');
    }
    return AndroidOfflineStoragePlan(
      id: _identity(value['id'], token: true),
      source: source,
      target: target,
      targetGeneration: generation,
    );
  }
}

/// Complete authoritative device snapshot. Health is runtime evidence, not a
/// portable preference or a new authorization to execute download jobs.
final class AndroidOfflineStorageSnapshot {
  AndroidOfflineStorageSnapshot({
    required this.bootId,
    required this.revision,
    required this.storageGeneration,
    required this.active,
    required this.pending,
    required this.health,
    this.configurationValid = true,
    this.recoveryRequired = false,
    this.warning,
    Iterable<OfflineMediaStoreDescriptor> retained = const [],
  }) : retained = List.unmodifiable(retained);

  final String bootId;
  final int revision;
  final int storageGeneration;
  final OfflineMediaStoreDescriptor? active;
  final AndroidOfflineStoragePlan? pending;
  final AndroidOfflineStorageHealth health;
  final bool configurationValid;

  /// Durable migration/configuration recovery, independent of a held lease.
  final bool recoveryRequired;
  final String? warning;
  final List<OfflineMediaStoreDescriptor> retained;
  bool get isPrivate => active == null;
  bool get migrationPending => pending != null;

  Map<String, Object?> toJson() {
    final value = <String, Object?>{
      'version': 1,
      'bootId': bootId,
      'revision': revision,
      'storageGeneration': storageGeneration,
      'active': active?.toJson(),
      'pending': pending?.toJson(),
      'health': health.name,
      'configurationValid': configurationValid,
      'recoveryRequired': recoveryRequired,
      'warning': warning,
      'retained': [for (final store in retained) store.toJson()],
    };
    fromJson(value);
    return value;
  }

  static AndroidOfflineStorageSnapshot fromJson(Object? value) {
    if (value is! Map) throw const FormatException('Invalid storage snapshot');
    _fields(value, {
      'version',
      'bootId',
      'revision',
      'storageGeneration',
      'active',
      'pending',
      'health',
      'configurationValid',
      'recoveryRequired',
      'warning',
      'retained',
    });
    if (value['version'] is! int ||
        value['version'] != 1 ||
        value['configurationValid'] is! bool ||
        value['recoveryRequired'] is! bool) {
      throw const FormatException('Unsupported storage snapshot');
    }
    final active = _descriptor(value['active']);
    final generation = _counter(value['storageGeneration']);
    final pending = value['pending'] == null
        ? null
        : AndroidOfflineStoragePlan.fromJson(value['pending']);
    final planned =
        pending == null ||
        (pending.targetGeneration > generation && pending.source == active);
    final applied =
        pending != null &&
        pending.targetGeneration == generation &&
        pending.target == active;
    if ((active != null && active.storageGeneration != generation) ||
        (!planned && !applied) ||
        (applied && value['recoveryRequired'] != true) ||
        (value['recoveryRequired'] == true &&
            pending == null &&
            value['configurationValid'] == true)) {
      throw const FormatException('Inconsistent storage snapshot');
    }
    final health = AndroidOfflineStorageHealth.values
        .where((v) => v.name == value['health'])
        .firstOrNull;
    final warning = value['warning'];
    final retained = value['retained'];
    if (health == null ||
        (warning != null &&
            (warning is! String ||
                warning.length > 4096 ||
                warning.contains('\u0000'))) ||
        retained is! List ||
        retained.length > maximumAndroidStorageRetainedStores) {
      throw const FormatException('Invalid storage health');
    }
    return AndroidOfflineStorageSnapshot(
      bootId: _identity(value['bootId']),
      revision: _counter(value['revision']),
      storageGeneration: generation,
      active: active,
      pending: pending,
      health: health,
      configurationValid: value['configurationValid'] as bool,
      recoveryRequired: value['recoveryRequired'] as bool,
      warning: warning as String?,
      retained: retained.map(OfflineMediaStoreDescriptor.fromJson),
    );
  }
}

final class AndroidOfflineStorageException implements Exception {
  const AndroidOfflineStorageException(this.message);
  final String message;
  @override
  String toString() => message;
}
