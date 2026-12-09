import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../domain/android_offline_storage.dart';
import '../domain/offline_media_store.dart';

typedef AndroidMediaStoreVerifier = Future<void> Function(
  OfflineMediaStoreDescriptor? descriptor,
);
typedef AndroidMediaStoreMigrator = Future<void> Function(
  String planId,
  OfflineMediaStoreDescriptor? target,
  Future<void> Function(OfflineMediaStoreDescriptor?) commitActive,
);

/// Device configuration belongs to the single headless Owner. The migration
/// journal/media manager commits first; active configuration is acknowledged
/// separately, retaining the exact plan until all recovery steps complete.
class AndroidOfflineStorageCoordinator extends ChangeNotifier {
  AndroidOfflineStorageCoordinator({
    required this.bootId,
    required this.controlDirectory,
    required this.verifyStore,
    required this.migrate,
    this.verifyGrantedStore,
  });

  final String bootId;
  final Directory controlDirectory;
  final AndroidMediaStoreVerifier verifyStore;
  final AndroidMediaStoreMigrator migrate;
  final Future<void> Function(OfflineNativeStore)? verifyGrantedStore;
  _Configuration _configuration = const _Configuration();
  bool _configurationValid = true;
  bool _blocked = true;
  bool _applying = false;
  bool _closed = false;
  String? _warning;
  AndroidOfflineStorageHealth _health = AndroidOfflineStorageHealth.unavailable;
  Future<void> _tail = Future.value();
  Future<void>? _initialization;
  Future<void>? _closing;

  File get _file =>
      File(p.join(controlDirectory.path, 'android-offline-storage.json'));
  OfflineMediaStoreDescriptor? get activeDescriptor => _configuration.active;
  AndroidOfflineStoragePlan? get pendingPlan => _configuration.pending;
  bool get applying => _applying;
  bool get appliedPending => _configuration.applied;
  bool get recoveryRequired =>
      !_configurationValid || _configuration.migrationStarted;

  OfflineNativeStore effectiveNativeStore(OfflineNativeStore original) =>
      _configuration.grantOverrides
          .where((value) => _sameNativeRoot(value, original))
          .firstOrNull ??
      original;

  AndroidOfflineStorageSnapshot get snapshot => AndroidOfflineStorageSnapshot(
    bootId: bootId,
    revision: _configuration.revision,
    storageGeneration: _configuration.generation,
    active: _configuration.active,
    pending: _configuration.pending,
    health: _applying
        ? AndroidOfflineStorageHealth.migrating
        : _blocked || recoveryRequired
        ? AndroidOfflineStorageHealth.recoveryRequired
        : _health,
    configurationValid: _configurationValid,
    recoveryRequired: recoveryRequired,
    warning: _warning,
    retained: _configuration.retained,
  );

  void _notify() {
    if (!_closed) notifyListeners();
  }

  void setRecoveryBlocked(bool value) {
    if (_closed || _blocked == value) return;
    _blocked = value;
    _notify();
  }

  Future<T> _serialize<T>(Future<T> Function() action) {
    if (_closed) return Future.error(StateError('离线存储正在关闭'));
    final task = _tail.then((_) => action());
    _tail = task.then<void>((_) {}, onError: (Object _) {});
    return task;
  }

  Future<void> initialize() => _initialization ??= _serialize(() async {
    await controlDirectory.create(recursive: true);
    try {
      final loaded = await _read();
      if (loaded == null) {
        await _save(const _Configuration());
      } else {
        _configuration = loaded;
      }
      _configurationValid = true;
    } catch (_) {
      _configurationValid = false;
      _warning = '离线目录配置未能确认，原有音频与曲库已保留；请重试读取。';
      _health = AndroidOfflineStorageHealth.unavailable;
    }
    _notify();
  });

  Future<void> refresh() => _serialize(() async {
    try {
      try {
        final loaded = await _read();
        if (loaded == null) {
          throw const FormatException('Missing storage configuration');
        }
        _configuration = loaded;
        _configurationValid = true;
      } catch (_) {
        _configurationValid = false;
        rethrow;
      }
      await verifyStore(_configuration.active);
      _health = AndroidOfflineStorageHealth.ready;
      _warning = recoveryRequired ? '迁移恢复步骤仍待确认，请重试迁移。' : null;
    } catch (_) {
      _health = AndroidOfflineStorageHealth.unavailable;
      _warning = '离线目录暂不可用，请重新授权或重试；下载记录和关联已保留。';
    }
    _notify();
  });

  void _checkExpected(int revision, int generation) {
    if (!_configurationValid ||
        revision != _configuration.revision ||
        generation != _configuration.generation ||
        _applying) {
      throw const AndroidOfflineStorageException('离线目录状态已变化，请刷新后重试。');
    }
  }

  static String _newId() => List.generate(
    16,
    (_) => Random.secure().nextInt(256),
  ).map((v) => v.toRadixString(16).padLeft(2, '0')).join();

  Future<AndroidOfflineStorageSnapshot> plan({
    required int expectedRevision,
    required int expectedGeneration,
    required OfflineNativeStore? targetStore,
  }) => _serialize(() async {
    _checkExpected(expectedRevision, expectedGeneration);
    if (_blocked || recoveryRequired || _configuration.pending != null) {
      throw const AndroidOfflineStorageException('已有迁移或数据维护尚未完成，请先完成或取消。');
    }
    if (_configuration.generation >= maximumOfflineStorageGeneration ||
        _configuration.revision > maximumOfflineStorageGeneration - 4) {
      throw const AndroidOfflineStorageException('离线目录代次已到上限。');
    }
    final generation = _configuration.generation + 1;
    final target = targetStore == null
        ? null
        : OfflineMediaStoreDescriptor(
            kind: OfflineMediaStoreKind.androidSaf,
            storeId: targetStore.storeId,
            storageGeneration: generation,
            nativeStore: targetStore,
          );
    target?.toJson();
    if (targetStore == _configuration.active?.nativeStore ||
        (targetStore == null && _configuration.active == null)) {
      throw const AndroidOfflineStorageException('所选目录已经是当前目录。');
    }
    final freshVerifier = verifyGrantedStore;
    if (targetStore != null && freshVerifier != null) {
      await freshVerifier(targetStore);
    } else {
      await verifyStore(target);
    }
    final plan = AndroidOfflineStoragePlan(
      id: _newId(),
      source: _configuration.active,
      target: target,
      targetGeneration: generation,
    );
    await _save(
      _configuration.copyWith(
        revision: _configuration.revision + 1,
        pending: plan,
        applied: false,
        migrationStarted: false,
      ),
    );
    _warning = null;
    _notify();
    return snapshot;
  });

  Future<AndroidOfflineStorageSnapshot> cancel({
    required int expectedRevision,
    required int expectedGeneration,
    required String planId,
  }) => _serialize(() async {
    _checkExpected(expectedRevision, expectedGeneration);
    if (_configuration.pending?.id != planId || recoveryRequired) {
      throw const AndroidOfflineStorageException('迁移计划不能取消，请刷新后重试。');
    }
    await _save(
      _configuration.copyWith(
        revision: _configuration.revision + 1,
        clearPending: true,
        applied: false,
        migrationStarted: false,
      ),
    );
    _warning = null;
    _notify();
    return snapshot;
  });

  /// Repairs only the durable grant binding of this exact started plan. Media
  /// descriptors and publication identities remain intact; migration recovery
  /// verifies every original document with the new grant before publication.
  Future<AndroidOfflineStorageSnapshot> reauthorize({
    required int expectedRevision,
    required int expectedGeneration,
    required String planId,
    required List<OfflineNativeStore> renewedStores,
  }) => _serialize(() async {
    _checkExpected(expectedRevision, expectedGeneration);
    final plan = _configuration.pending;
    if (plan?.id != planId ||
        !_configuration.migrationStarted ||
        renewedStores.isEmpty ||
        renewedStores.length > 2) {
      throw const AndroidOfflineStorageException('迁移授权恢复状态已变化，请刷新后重试。');
    }
    final roots = [
      plan!.source?.nativeStore,
      plan.target?.nativeStore,
    ].whereType<OfflineNativeStore>().toList();
    final ids = <String>{};
    for (final store in renewedStores) {
      store.toJson();
      if (!ids.add(store.storeId) ||
          !roots.any((value) => _sameNativeRoot(value, store))) {
        throw const AndroidOfflineStorageException('只能重新授权此迁移原有的目录。');
      }
      final verifier = verifyGrantedStore;
      if (verifier != null) {
        await verifier(store);
      } else {
        final descriptor = [plan.source, plan.target]
            .whereType<OfflineMediaStoreDescriptor>()
            .firstWhere((value) => _sameNativeRoot(value.nativeStore!, store));
        await verifyStore(
          OfflineMediaStoreDescriptor(
            kind: descriptor.kind,
            storeId: store.storeId,
            storageGeneration: descriptor.storageGeneration,
            nativeStore: store,
          ),
        );
      }
    }
    final bindings = [
      ..._configuration.grantOverrides.where(
        (old) => !renewedStores.any((value) => _sameNativeRoot(old, value)),
      ),
      ...renewedStores,
    ];
    if (bindings.length > maximumAndroidStorageRetainedStores) {
      throw const AndroidOfflineStorageException('目录授权恢复记录已到上限。');
    }
    await _save(
      _configuration.copyWith(
        revision: _configuration.revision + 1,
        grantOverrides: bindings,
      ),
    );
    _warning = '目录授权已更新，请重试同一迁移。';
    _notify();
    return snapshot;
  });

  /// Caller must have revoked all UI/Owner producers and obtained the exact
  /// maintenance capability (or be the cold Owner before ordinary admission).
  Future<AndroidOfflineStorageSnapshot> apply({
    required int expectedRevision,
    required int expectedGeneration,
    required String planId,
  }) => _serialize(() async {
    _checkExpected(expectedRevision, expectedGeneration);
    final plan = _configuration.pending;
    if (plan == null || plan.id != planId) {
      throw const AndroidOfflineStorageException('迁移计划已变化，请刷新后重试。');
    }
    _applying = true;
    _warning = null;
    _notify();
    try {
      // Persist the fence before any provider or migration I/O. Once started,
      // this exact plan can only be completed, including after a process death.
      if (!_configuration.migrationStarted) {
        await _save(
          _configuration.copyWith(
            revision: _configuration.revision + 1,
            migrationStarted: true,
            grantOverrides: plan.target?.nativeStore == null
                ? _configuration.grantOverrides
                : [
                    ..._configuration.grantOverrides.where(
                      (value) =>
                          !_sameNativeRoot(value, plan.target!.nativeStore!),
                    ),
                    plan.target!.nativeStore!,
                  ],
          ),
        );
      }
      await verifyStore(plan.target);
      await migrate(plan.id, plan.target, (target) async {
        if (target != plan.target) {
          throw const FormatException('Migration target changed');
        }
        if (_configuration.applied &&
            _configuration.active == target &&
            _configuration.generation == plan.targetGeneration) {
          return;
        }
        final retained = <OfflineMediaStoreDescriptor>{
          ..._configuration.retained,
          if (plan.source != null && !_sameRoot(plan.source!, target))
            plan.source!,
        };
        if (retained.length > maximumAndroidStorageRetainedStores) {
          throw const AndroidOfflineStorageException('保留目录已到上限，请先处理旧副本。');
        }
        await _save(
          _configuration.copyWith(
            revision: _configuration.revision + 1,
            generation: plan.targetGeneration,
            active: target,
            clearActive: target == null,
            applied: true,
            retained: retained,
          ),
        );
      });
      if (!_configuration.applied ||
          _configuration.active != plan.target ||
          _configuration.generation != plan.targetGeneration) {
        throw const FormatException(
          'Active storage commit was not acknowledged',
        );
      }
      await _save(
        _configuration.copyWith(
          revision: _configuration.revision + 1,
          clearPending: true,
          applied: false,
          migrationStarted: false,
        ),
      );
      _health = AndroidOfflineStorageHealth.ready;
      _applying = false;
      return snapshot;
    } catch (_) {
      _health = AndroidOfflineStorageHealth.unavailable;
      _warning = '离线目录迁移未完成，恢复记录、音频和关联已保留；请重试。';
      rethrow;
    } finally {
      _applying = false;
      _notify();
    }
  });

  Future<void> recoverAtColdStartup() async {
    await initialize();
    final plan = pendingPlan;
    if (!_configurationValid || plan == null) return;
    await apply(
      expectedRevision: _configuration.revision,
      expectedGeneration: _configuration.generation,
      planId: plan.id,
    );
  }

  bool _sameRoot(
    OfflineMediaStoreDescriptor source,
    OfflineMediaStoreDescriptor? target,
  ) {
    final a = source.nativeStore;
    final b = target?.nativeStore;
    return a != null && b != null && _sameNativeRoot(a, b);
  }

  bool _sameNativeRoot(OfflineNativeStore a, OfflineNativeStore b) =>
      a.storeId == b.storeId &&
      a.treeUri == b.treeUri &&
      a.rootUri == b.rootUri &&
      a.markerUri == b.markerUri;

  Future<_Configuration?> _read() async {
    final type = await FileSystemEntity.type(_file.path, followLinks: false);
    if (type == FileSystemEntityType.notFound) return null;
    if (type != FileSystemEntityType.file ||
        await _file.length() > 256 * 1024) {
      throw const FormatException('Invalid storage configuration');
    }
    return _Configuration.fromJson(jsonDecode(await _file.readAsString()));
  }

  Future<void> _save(_Configuration next) async {
    _Configuration.fromJson(next.toJson());
    final encoded = jsonEncode(next.toJson());
    if (utf8.encode(encoded).length > 256 * 1024) {
      throw const AndroidOfflineStorageException('离线目录控制记录已到容量上限。');
    }
    final temporary = File('${_file.path}.tmp');
    final type = await FileSystemEntity.type(
      temporary.path,
      followLinks: false,
    );
    if (type != FileSystemEntityType.notFound &&
        type != FileSystemEntityType.file) {
      throw const FormatException('Invalid storage temporary file');
    }
    try {
      await temporary.writeAsString(encoded, flush: true);
      await temporary.rename(_file.path);
      final readback = await _read();
      if (readback == null || jsonEncode(readback.toJson()) != encoded) {
        throw const FormatException('Storage commit was not confirmed');
      }
      _configuration = readback;
      _configurationValid = true;
    } catch (_) {
      try {
        final readback = await _read();
        if (readback != null) _configuration = readback;
      } catch (_) {
        _configurationValid = false;
      }
      rethrow;
    }
  }

  Future<void> close() {
    final existing = _closing;
    if (existing != null) return existing;
    _closed = true;
    return _closing = _tail;
  }
}

final class _Configuration {
  const _Configuration({
    this.revision = 1,
    this.generation = 1,
    this.active,
    this.pending,
    this.applied = false,
    this.migrationStarted = false,
    this.retained = const [],
    this.grantOverrides = const [],
  });
  final int revision;
  final int generation;
  final OfflineMediaStoreDescriptor? active;
  final AndroidOfflineStoragePlan? pending;
  final bool applied;
  final bool migrationStarted;
  final List<OfflineMediaStoreDescriptor> retained;
  final List<OfflineNativeStore> grantOverrides;

  _Configuration copyWith({
    int? revision,
    int? generation,
    OfflineMediaStoreDescriptor? active,
    bool clearActive = false,
    AndroidOfflineStoragePlan? pending,
    bool clearPending = false,
    bool? applied,
    bool? migrationStarted,
    Iterable<OfflineMediaStoreDescriptor>? retained,
    Iterable<OfflineNativeStore>? grantOverrides,
  }) => _Configuration(
    revision: revision ?? this.revision,
    generation: generation ?? this.generation,
    active: clearActive ? null : active ?? this.active,
    pending: clearPending ? null : pending ?? this.pending,
    applied: applied ?? this.applied,
    migrationStarted: migrationStarted ?? this.migrationStarted,
    retained: retained == null ? this.retained : List.unmodifiable(retained),
    grantOverrides: grantOverrides == null
        ? this.grantOverrides
        : List.unmodifiable(grantOverrides),
  );

  Map<String, Object?> toJson() => {
    'version': 1,
    'revision': revision,
    'generation': generation,
    'active': active?.toJson(),
    'pending': pending?.toJson(),
    'applied': applied,
    'migrationStarted': migrationStarted,
    'retained': [for (final store in retained) store.toJson()],
    'grantOverrides': [for (final store in grantOverrides) store.toJson()],
  };

  static _Configuration fromJson(Object? raw) {
    if (raw is! Map ||
        raw.length != 9 ||
        raw['version'] is! int ||
        raw['version'] != 1 ||
        !const {
          'version',
          'revision',
          'generation',
          'active',
          'pending',
          'applied',
          'migrationStarted',
          'grantOverrides',
          'retained',
        }.containsAll(raw.keys) ||
        raw['applied'] is! bool ||
        raw['migrationStarted'] is! bool ||
        raw['grantOverrides'] is! List ||
        (raw['grantOverrides'] as List).length >
            maximumAndroidStorageRetainedStores) {
      throw const FormatException('Invalid storage configuration');
    }
    final state = AndroidOfflineStorageSnapshot.fromJson({
      'version': 1,
      'bootId': 'configuration',
      'revision': raw['revision'],
      'storageGeneration': raw['generation'],
      'active': raw['active'],
      'pending': raw['pending'],
      'health': 'ready',
      'configurationValid': true,
      'recoveryRequired': raw['migrationStarted'],
      'warning': null,
      'retained': raw['retained'],
    });
    final applied = raw['applied'] as bool;
    final started = raw['migrationStarted'] as bool;
    if ((started && state.pending == null) || (applied && !started)) {
      throw const FormatException('Invalid migration recovery state');
    }
    if (applied !=
        (state.pending != null &&
            state.pending!.target == state.active &&
            state.pending!.targetGeneration == state.storageGeneration)) {
      throw const FormatException('Invalid applied migration state');
    }
    final grants = (raw['grantOverrides'] as List)
        .map(OfflineNativeStore.fromJson)
        .toList();
    final known =
        [
              state.active,
              state.pending?.source,
              state.pending?.target,
              ...state.retained,
            ]
            .whereType<OfflineMediaStoreDescriptor>()
            .map((value) => value.nativeStore)
            .whereType<OfflineNativeStore>();
    final ids = <String>{};
    for (final store in grants) {
      if (!ids.add(store.storeId) ||
          !known.any(
            (value) =>
                value.storeId == store.storeId &&
                value.treeUri == store.treeUri &&
                value.rootUri == store.rootUri &&
                value.markerUri == store.markerUri,
          )) {
        throw const FormatException('Invalid storage grant binding');
      }
    }
    return _Configuration(
      revision: state.revision,
      generation: state.storageGeneration,
      active: state.active,
      pending: state.pending,
      applied: applied,
      migrationStarted: started,
      retained: state.retained,
      grantOverrides: grants,
    );
  }
}
