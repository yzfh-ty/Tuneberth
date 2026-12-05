import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../../library/domain/music_track.dart';
import '../domain/offline_download.dart';
import '../domain/offline_promotion.dart';
import 'offline_directory_lease.dart';
import 'offline_partial_file.dart';

export 'offline_directory_lease.dart';

final class OfflineDirectoryPlan {
  const OfflineDirectoryPlan({
    required this.id,
    required this.storeId,
    required this.sourcePath,
    required this.targetPath,
  });

  final String id;
  final String storeId;
  final String sourcePath;
  final String targetPath;

  Map<String, Object?> toJson() => {
    'version': 1,
    'id': id,
    'storeId': storeId,
    'sourcePath': sourcePath,
    'targetPath': targetPath,
  };

  static OfflineDirectoryPlan fromJson(Object? raw) {
    if (raw is! Map ||
        raw['version'] != 1 ||
        raw['id'] is! String ||
        !_token.hasMatch(raw['id'] as String) ||
        raw['storeId'] is! String ||
        !_token.hasMatch(raw['storeId'] as String) ||
        raw['sourcePath'] is! String ||
        raw['targetPath'] is! String ||
        !p.isAbsolute(raw['sourcePath'] as String) ||
        !p.isAbsolute(raw['targetPath'] as String)) {
      throw const FormatException('离线目录迁移计划无效，请保留原目录并重新选择');
    }
    return OfflineDirectoryPlan(
      id: raw['id'] as String,
      storeId: raw['storeId'] as String,
      sourcePath: raw['sourcePath'] as String,
      targetPath: raw['targetPath'] as String,
    );
  }
}

final class OfflineDirectoryStartup<T> {
  const OfflineDirectoryStartup({
    required this.manager,
    required this.directory,
    this.migrated = false,
    this.retainedSourcePath,
    this.warning,
  });

  final T manager;
  final Directory directory;
  final bool migrated;
  final String? retainedSourcePath;
  final String? warning;
}

final class OfflineDirectoryException implements Exception {
  const OfflineDirectoryException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// A test/process-interruption signal. Unlike normal failures it deliberately
/// leaves the durable journal at its last phase for the next launch to recover.
final class OfflineDirectoryInterrupted implements Exception {
  const OfflineDirectoryInterrupted();
}

final _token = RegExp(r'^[a-f0-9]{32}$');
final _cacheId = RegExp(r'^[a-f0-9]{64}$');
final _sha1 = RegExp(r'^[a-fA-F0-9]{40}$');
final _sha256 = RegExp(r'^[a-f0-9]{64}$');
final _body = RegExp(r'^[a-f0-9]{64}\.[a-z0-9]{1,8}$');
final _partial = RegExp(
  r'^[a-f0-9]{64}\.[a-z0-9]{1,8}\.part(?:\.resume\.json(?:\.tmp)?)?$',
);
final _backup = RegExp(r'^manifest\.corrupt\.\d+\.json$');

/// Desktop-only restart coordinator. It is called before any native playback
/// reader or manager starts. All persistence callbacks must acknowledge a
/// durable write and read it back before completing. Catalog reconciliation
/// must upsert a complete stable-ID snapshot in one database transaction.
final class OfflineDirectoryCoordinator {
  OfflineDirectoryCoordinator({
    required this.supportDirectory,
    required this.defaultDirectory,
    this.onStage,
    this.availableBytes,
  });

  static const managedDirectoryName = 'Tuneberth离线音频';
  static const markerName = '.tuneberth-offline-store.json';
  final Directory supportDirectory;
  final Directory defaultDirectory;

  /// Optional fault injection/diagnostics. No song metadata, URL or token is
  /// supplied. Throw [OfflineDirectoryInterrupted] to model a process crash.
  final Future<void> Function(String stage)? onStage;

  /// A platform integration may supply reliable free capacity. Null means the
  /// capacity is unknown, never zero; actual bounded writes remain authoritative.
  final Future<int?> Function(Directory directory)? availableBytes;
  OfflineDirectoryLease? _lifecycle;

  /// Dispose after the manager has drained and released its directory lease.
  Future<void> close() async {
    final lease = _lifecycle;
    _lifecycle = null;
    await lease?.release();
  }

  Future<String> storeIdForDirectory(Directory directory) async {
    final canonical = await OfflineDirectoryLease.canonicalize(directory);
    final marker = await _readMarker(Directory(canonical));
    if (marker == null) throw const OfflineDirectoryException('离线目录管理标识缺失');
    return marker['storeId'] as String;
  }

  /// Cancel only a plan that has not begun changing the catalog/preferences.
  /// Staged target files are retained; cancellation never deletes audio.
  Future<void> cancelPending(OfflineDirectoryPlan plan) async {
    final existing = _lifecycle;
    final lease =
        existing ??
        await OfflineDirectoryLease.acquire(
          Directory(
            p.join(supportDirectory.path, 'offline-directory-transactions'),
          ),
          create: true,
        );
    try {
      final journal = _DirectoryJournal(lease.directory);
      final state = await journal.read();
      if (state == null ||
          OfflineDirectoryPlan.fromJson(state['plan']).id != plan.id) {
        return;
      }
      if (!const [
        'preparing',
        'ready',
        'rolledBack',
        'sourceResumed',
        'abandoned',
      ].contains(state['phase'])) {
        throw const OfflineDirectoryException('离线目录正在恢复提交，请重启完成恢复后再修改计划');
      }
      await _phase(journal, state, 'abandoned', notify: false);
    } finally {
      if (existing == null) await lease.release();
    }
  }

  static String _newId() {
    final random = Random.secure();
    return List.generate(
      16,
      (_) => random.nextInt(256),
    ).map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();
  }

  static bool _same(String a, String b) =>
      OfflineDirectoryLease.pathKey(a) == OfflineDirectoryLease.pathKey(b);

  static bool _contains(String parent, String child) => p.isWithin(
    OfflineDirectoryLease.pathKey(parent),
    OfflineDirectoryLease.pathKey(child),
  );

  static void _checkPair(String source, String target) {
    if (_same(source, target) ||
        _contains(source, target) ||
        _contains(target, source)) {
      throw const OfflineDirectoryException('新旧离线目录不能相同，也不能互相包含');
    }
  }

  Future<OfflineDirectoryPlan> plan({
    required Directory sourceDirectory,
    required Directory targetDirectory,
    List<String> localLibraryRoots = const [],
  }) async {
    _checkPlatform();
    final source = await OfflineDirectoryLease.canonicalize(sourceDirectory);
    final target = await OfflineDirectoryLease.canonicalize(
      targetDirectory,
      allowMissing: true,
    );
    _checkPair(source, target);
    for (final root in localLibraryRoots) {
      if (root.startsWith('content:')) continue;
      final local = await OfflineDirectoryLease.canonicalize(
        Directory(root),
        allowMissing: true,
      );
      if (_same(local, target) ||
          _contains(local, target) ||
          _contains(target, local)) {
        throw const OfflineDirectoryException('离线目录不能与本地曲库扫描目录重叠');
      }
    }
    final marker = await _readMarker(Directory(source));
    final result = OfflineDirectoryPlan(
      id: _newId(),
      storeId: marker?['storeId'] as String? ?? _newId(),
      sourcePath: source,
      targetPath: target,
    );
    final lease = await OfflineDirectoryLease.acquire(
      Directory(target),
      create: true,
    );
    try {
      await _checkTarget(lease.directory, result, allowOwned: false);
      await _probe(lease.directory);
    } finally {
      await lease.release();
    }
    return result;
  }

  void _checkPlatform() {
    if (!Platform.isWindows && !Platform.isLinux) {
      throw const OfflineDirectoryException('自定义离线目录当前仅支持 Windows 和 Linux');
    }
  }

  Future<OfflineDirectoryStartup<T>> openForStartup<T>({
    required String? activePath,
    String? activeStoreId,
    bool hasExistingOfflineTracks = false,
    required OfflineDirectoryPlan? pendingPlan,
    required Future<void> Function(String path) saveActivePath,
    required Future<void> Function() clearPendingPlan,
    required Future<void> Function(List<MusicTrack> tracks) reconcileCatalog,
    required Future<T> Function(
      Directory directory,
      OfflineDirectoryLease lease,
    )
    openManager,
  }) async {
    _checkPlatform();
    if (_lifecycle != null) throw StateError('离线存储协调器已经启动');
    await supportDirectory.create(recursive: true);
    // A separate fixed lifecycle lock serializes preference/journal commits.
    // Source/target locks are acquired in canonical order below.
    final lifecycle = await OfflineDirectoryLease.acquire(
      Directory(
        p.join(supportDirectory.path, 'offline-directory-transactions'),
      ),
      create: true,
    );
    _lifecycle = lifecycle;
    var opened = false;
    try {
      final journal = _DirectoryJournal(lifecycle.directory);
      final previous = await journal.read();
      final previousPhase = previous?['phase'];
      var effectivePlan = pendingPlan;
      if (previous != null &&
          previousPhase != 'committed' &&
          previousPhase != 'rolledBack' &&
          previousPhase != 'abandoned') {
        final recovering = OfflineDirectoryPlan.fromJson(previous['plan']);
        if (pendingPlan != null && pendingPlan.id != recovering.id) {
          throw const OfflineDirectoryException('存在未恢复的离线目录事务，请先恢复上次迁移');
        }
        // An acknowledged active switch can outlive a pending preference;
        // journal recovery must finish even if the pending key was cleared.
        effectivePlan = recovering;
      }
      if (effectivePlan == null) {
        final path = activePath ?? defaultDirectory.path;
        final directory = Directory(path);
        final create = activePath == null;
        if (!create && !await directory.exists()) {
          throw const OfflineDirectoryException('当前离线目录不可用，请重新连接存储后重启；曲库关联已保留');
        }
        final lease = await OfflineDirectoryLease.acquire(
          directory,
          create: create,
        );
        try {
          final marker = await _readMarker(lease.directory);
          if (activePath != null && marker == null) {
            throw const OfflineDirectoryException(
              '当前离线目录缺少管理标识，请恢复原目录；曲库关联已保留',
            );
          }
          if (activePath != null &&
              (activeStoreId == null || marker!['storeId'] != activeStoreId)) {
            throw const OfflineDirectoryException(
              '当前路径的下载数据集与已保存标识不一致，曲库关联已保留',
            );
          }
          // Check a preexisting manifest before manager initialization can
          // rename/overwrite it and publish an empty catalog on decode failure.
          var virgin =
              activePath == null && marker == null && !hasExistingOfflineTracks;
          if (virgin) {
            await for (final entity in lease.directory.list(
              followLinks: false,
            )) {
              if (p.basename(entity.path) != '.lock') {
                virgin = false;
                break;
              }
            }
          }
          final snapshot = await _snapshot(
            lease.directory,
            allowEmpty: virgin,
            verifyCompleted: false,
          );
          if (virgin) {
            await _publishManifest(lease.directory, snapshot.manifest);
          }
          if (marker == null) {
            await _writeMarker(lease.directory, _newId());
          }
          if (activePath == null) await saveActivePath(lease.directory.path);
          final manager = await openManager(lease.directory, lease);
          opened = true;
          return OfflineDirectoryStartup(
            manager: manager,
            directory: lease.directory,
            retainedSourcePath: previousPhase == 'committed'
                ? OfflineDirectoryPlan.fromJson(previous!['plan']).sourcePath
                : null,
          );
        } catch (_) {
          await lease.release();
          rethrow;
        }
      }
      if (activePath != null &&
          activeStoreId != null &&
          effectivePlan.storeId != activeStoreId) {
        throw const OfflineDirectoryException('迁移计划所属数据集与活动存储标识不一致，曲库关联已保留');
      }
      final resumeMutableTarget =
          previous != null &&
          OfflineDirectoryPlan.fromJson(previous['plan']).id ==
              effectivePlan.id &&
          const [
            'activeUpdated',
            'managerOpening',
            'managerConfirmed',
            'committed',
          ].contains(previousPhase);
      final result = resumeMutableTarget
          ? await _recoverActive<T>(
              effectivePlan,
              journal: journal,
              state: previous,
              saveActivePath: saveActivePath,
              clearPendingPlan: clearPendingPlan,
              reconcileCatalog: reconcileCatalog,
              openManager: openManager,
            )
          : previous != null &&
                previousPhase == 'sourceResumed' &&
                OfflineDirectoryPlan.fromJson(previous['plan']).id ==
                    effectivePlan.id
          ? await _openResumedSource<T>(effectivePlan, openManager)
          : await _migrate<T>(
              effectivePlan,
              activePath: activePath,
              journal: journal,
              previous: previous,
              saveActivePath: saveActivePath,
              clearPendingPlan: clearPendingPlan,
              reconcileCatalog: reconcileCatalog,
              openManager: openManager,
            );
      opened = true;
      return result;
    } finally {
      if (!opened) await close();
    }
  }

  Future<OfflineDirectoryStartup<T>> _openResumedSource<T>(
    OfflineDirectoryPlan plan,
    Future<T> Function(Directory, OfflineDirectoryLease) openManager,
  ) async {
    final lease = await OfflineDirectoryLease.acquire(
      Directory(plan.sourcePath),
    );
    try {
      final marker = await _readMarker(lease.directory);
      if (marker == null || marker['storeId'] != plan.storeId) {
        throw const OfflineDirectoryException('原离线数据集管理标识不匹配，曲库关联已保留');
      }
      await _snapshot(
        lease.directory,
        allowEmpty: false,
        verifyCompleted: false,
      );
      final manager = await openManager(lease.directory, lease);
      return OfflineDirectoryStartup(
        manager: manager,
        directory: lease.directory,
        warning: '上次迁移失败后原目录已恢复使用；请取消待迁移计划，再选择新的空目录。已复制的目标资料仍保留。',
      );
    } catch (_) {
      await lease.release();
      rethrow;
    }
  }

  Future<OfflineDirectoryStartup<T>> _recoverActive<T>(
    OfflineDirectoryPlan plan, {
    required _DirectoryJournal journal,
    required Map<String, dynamic> state,
    required Future<void> Function(String) saveActivePath,
    required Future<void> Function() clearPendingPlan,
    required Future<void> Function(List<MusicTrack>) reconcileCatalog,
    required Future<T> Function(Directory, OfflineDirectoryLease) openManager,
  }) async {
    // Once startup may have handed this target to a live manager, its current
    // catalog is authoritative. Replaying the frozen source would lose songs
    // downloaded after a final journal/preference acknowledgement failed.
    final lease = await OfflineDirectoryLease.acquire(
      Directory(plan.targetPath),
    );
    var handedOff = false;
    try {
      if (!_same(lease.canonicalPath, plan.targetPath)) {
        throw const OfflineDirectoryException('活动迁移目标位置已改变，曲库关联已保留');
      }
      final marker = await _readMarker(lease.directory);
      if (marker == null ||
          marker['storeId'] != plan.storeId ||
          marker['planId'] != plan.id) {
        throw const OfflineDirectoryException('活动迁移目标管理标识无效，曲库关联已保留');
      }
      final current = await _snapshot(
        lease.directory,
        allowEmpty: false,
        verifyCompleted: false,
      );
      await reconcileCatalog(current.tracks);
      await saveActivePath(lease.directory.path);
      await _phase(journal, state, 'managerOpening');
      final manager = await openManager(lease.directory, lease);
      handedOff = true;
      String? warning;
      try {
        await _phase(journal, state, 'managerConfirmed');
        await clearPendingPlan();
        await _phase(journal, state, 'committed');
      } on OfflineDirectoryInterrupted {
        handedOff = false;
        rethrow;
      } catch (_) {
        warning = '离线目标已恢复，完成记录尚未保存；旧目录仍保留，下次启动将继续确认。';
      }
      return OfflineDirectoryStartup(
        manager: manager,
        directory: lease.directory,
        migrated: true,
        retainedSourcePath: plan.sourcePath,
        warning: warning,
      );
    } finally {
      if (!handedOff) await lease.release();
    }
  }

  Future<OfflineDirectoryStartup<T>> _migrate<T>(
    OfflineDirectoryPlan plan, {
    required String? activePath,
    required _DirectoryJournal journal,
    required Map<String, dynamic>? previous,
    required Future<void> Function(String) saveActivePath,
    required Future<void> Function() clearPendingPlan,
    required Future<void> Function(List<MusicTrack>) reconcileCatalog,
    required Future<T> Function(Directory, OfflineDirectoryLease) openManager,
  }) async {
    final source = await OfflineDirectoryLease.canonicalize(
      Directory(plan.sourcePath),
    );
    var target = plan.targetPath;
    final sourceLeaseAndTarget = <OfflineDirectoryLease>[];
    OfflineDirectoryLease? retained;
    _DirectorySnapshot? snapshot;
    Map<String, dynamic>? state;
    var catalogMayHaveChanged = false;
    var activeMayHaveChanged = false;
    var managerOpened = false;
    T? liveManager;
    try {
      target = await OfflineDirectoryLease.canonicalize(
        Directory(plan.targetPath),
        allowMissing: true,
      );
      if (!_same(source, plan.sourcePath) || !_same(target, plan.targetPath)) {
        throw const OfflineDirectoryException('离线目录位置已改变，请恢复原存储位置');
      }
      _checkPair(source, target);
      final paths = [source, target]
        ..sort(
          (a, b) =>
              OfflineDirectoryLease.pathKey(a)
                  .compareTo(OfflineDirectoryLease.pathKey(b)),
        );
      for (final path in paths) {
        sourceLeaseAndTarget.add(
          await OfflineDirectoryLease.acquire(
            Directory(path),
            create: _same(path, target),
          ),
        );
      }
      final sourceLease = sourceLeaseAndTarget.firstWhere(
        (e) => _same(e.canonicalPath, source),
      );
      final targetLease = sourceLeaseAndTarget.firstWhere(
        (e) => _same(e.canonicalPath, target),
      );
      final sourceMarker = await _readMarker(sourceLease.directory);
      if (sourceMarker != null && sourceMarker['storeId'] != plan.storeId) {
        throw const OfflineDirectoryException('源目录所属下载数据集已改变');
      }
      if (activePath != null &&
          !_same(activePath, source) &&
          !_same(activePath, target)) {
        throw const OfflineDirectoryException('活动离线目录与迁移计划不一致');
      }
      snapshot = await _snapshot(sourceLease.directory, allowEmpty: false);
      final recovering =
          previous != null &&
          OfflineDirectoryPlan.fromJson(previous['plan']).id == plan.id &&
          previous['phase'] != 'committed' &&
          previous['phase'] != 'abandoned';
      state = recovering ? previous : null;
      if (state != null) {
        catalogMayHaveChanged = const [
          'catalogIntent',
          'catalogUpdated',
          'activeIntent',
          'activeUpdated',
          'managerConfirmed',
          'managerOpening',
          'rollbackIntent',
        ].contains(state['phase']);
        activeMayHaveChanged = const [
          'activeIntent',
          'activeUpdated',
          'managerConfirmed',
          'managerOpening',
          'rollbackIntent',
        ].contains(state['phase']);
      }
      await _checkTarget(targetLease.directory, plan, allowOwned: recovering);
      await _probe(targetLease.directory);
      if (sourceMarker == null) {
        await _writeMarker(sourceLease.directory, plan.storeId);
      }
      if (state == null) {
        final files = await _inventory(sourceLease.directory, snapshot);
        final capacity = await availableBytes?.call(targetLease.directory);
        final requiredBytes =
            files.fold<int>(0, (sum, item) => sum + (item['size'] as int)) +
            utf8.encode(snapshot.manifest).length +
            1024 * 1024;
        if (capacity != null && capacity < requiredBytes) {
          throw const OfflineDirectoryException('目标可用空间不足，需要保留源副本并复制完整离线数据');
        }
        state = {
          'plan': plan.toJson(),
          'phase': 'preparing',
          'manifestSha256': sha256
              .convert(utf8.encode(snapshot.manifest))
              .toString(),
          'files': files,
        };
        await journal.write(state);
        await onStage?.call('preparing');
      } else {
        if (state['manifestSha256'] !=
            sha256.convert(utf8.encode(snapshot.manifest)).toString()) {
          throw const OfflineDirectoryException('迁移期间源索引已改变，请取消计划后重新选择');
        }
      }
      await _writeMarker(targetLease.directory, plan.storeId, planId: plan.id);
      await _checkOwnedContents(targetLease.directory, state);
      if (state['phase'] == 'preparing' || state['phase'] == 'rolledBack') {
        await _copyInventory(
          sourceLease.directory,
          targetLease.directory,
          state,
        );
        await _publishManifest(targetLease.directory, snapshot.manifest);
        await _phase(journal, state, 'ready');
      }
      await _verifyInventory(targetLease.directory, state);
      final targetSnapshot = await _snapshot(
        targetLease.directory,
        allowEmpty: true,
      );
      if (targetSnapshot.manifest != snapshot.manifest) {
        throw const OfflineDirectoryException('目标索引与源快照不一致');
      }
      catalogMayHaveChanged = true;
      await _phase(journal, state, 'catalogIntent');
      await reconcileCatalog(targetSnapshot.tracks);
      await _phase(journal, state, 'catalogUpdated');
      activeMayHaveChanged = true;
      await _phase(journal, state, 'activeIntent');
      await saveActivePath(target);
      await _phase(journal, state, 'activeUpdated');
      // Passing the exact lease prevents a gap between migration protection
      // and manager initialization. A second process cannot take the target.
      await _phase(journal, state, 'managerOpening');
      final manager = await openManager(targetLease.directory, targetLease);
      liveManager = manager;
      managerOpened = true;
      retained = targetLease;
      await _phase(journal, state, 'managerConfirmed');
      await clearPendingPlan();
      await _phase(journal, state, 'committed');
      return OfflineDirectoryStartup(
        manager: manager,
        directory: targetLease.directory,
        migrated: true,
        retainedSourcePath: source,
        warning: snapshot.recoveryFiles > 0
            ? '迁移成功；未受检查点承诺的片段已保留在目标恢复资料中，源目录仍完整保留'
            : null,
      );
    } on OfflineDirectoryInterrupted {
      // Simulated process death: release OS handles, never perform rollback.
      retained = null;
      rethrow;
    } catch (error) {
      // Once a live manager owns the target, calling the fallback callback
      // would leave two active services. Treat final preference/journal failure
      // as recoverable on the next launch; the caller disposes on startup error.
      if (managerOpened) {
        return OfflineDirectoryStartup(
          manager: liveManager as T,
          directory: retained!.directory,
          migrated: true,
          retainedSourcePath: source,
          warning: '离线目录已切换；完成记录尚待恢复，旧目录完整保留。下次启动将继续确认迁移。',
        );
      }
      var sourceLease = sourceLeaseAndTarget
          .where((e) => _same(e.canonicalPath, source))
          .firstOrNull;
      if (sourceLease == null) {
        sourceLease = await OfflineDirectoryLease.acquire(Directory(source));
        sourceLeaseAndTarget.add(sourceLease);
      }
      final sourceMarker = await _readMarker(sourceLease.directory);
      if (sourceMarker != null && sourceMarker['storeId'] != plan.storeId) {
        rethrow;
      }
      snapshot ??= await _snapshot(sourceLease.directory, allowEmpty: false);
      if (catalogMayHaveChanged || activeMayHaveChanged) {
        await _phase(journal, state!, 'rollbackIntent', notify: false);
        // The complete original snapshot is restored transactionally. No row
        // is removed/reinserted, preserving favorites/history/playlist links.
        await reconcileCatalog(snapshot.tracks);
        await saveActivePath(source);
        await _phase(journal, state, 'rolledBack', notify: false);
      }
      if (state != null) {
        await _phase(journal, state, 'sourceResumed', notify: false);
      }
      final manager = await openManager(sourceLease.directory, sourceLease);
      retained = sourceLease;
      return OfflineDirectoryStartup(
        manager: manager,
        directory: sourceLease.directory,
        warning: state == null
            ? '离线目录迁移未完成，继续使用原目录；待迁移计划已保留，可重试或取消。${_safeReason(error)}'
            : '离线目录迁移未完成，继续使用原目录；请取消计划并重新选择空目录，已复制的资料仍保留。${_safeReason(error)}',
      );
    } finally {
      for (final lease in sourceLeaseAndTarget.reversed) {
        if (!identical(lease, retained)) await lease.release();
      }
    }
  }

  String _safeReason(Object error) => error is OfflineDirectoryException
      ? error.message
      : '请检查目录可用性、剩余空间和写入权限。';

  Future<void> _phase(
    _DirectoryJournal journal,
    Map<String, dynamic> state,
    String phase, {
    bool notify = true,
  }) async {
    state['phase'] = phase;
    await journal.write(state);
    if (notify) await onStage?.call(phase);
  }

  Future<Map<String, dynamic>?> _readMarker(Directory directory) async {
    final file = File(p.join(directory.path, markerName));
    final type = await FileSystemEntity.type(file.path, followLinks: false);
    if (type == FileSystemEntityType.notFound) return null;
    if (type != FileSystemEntityType.file || await file.length() > 4096) {
      throw const OfflineDirectoryException('离线目录管理标识损坏');
    }
    final raw = jsonDecode(await file.readAsString());
    if (raw is! Map<String, dynamic> ||
        raw['version'] != 1 ||
        raw['storeId'] is! String ||
        !_token.hasMatch(raw['storeId'] as String) ||
        (raw['planId'] != null &&
            (raw['planId'] is! String ||
                !_token.hasMatch(raw['planId'] as String)))) {
      throw const OfflineDirectoryException('离线目录管理标识无效');
    }
    return raw;
  }

  Future<void> _writeMarker(
    Directory directory,
    String storeId, {
    String? planId,
  }) async {
    final existing = await _readMarker(directory);
    if (existing != null) {
      if (existing['storeId'] != storeId ||
          (planId != null && existing['planId'] != planId)) {
        throw const OfflineDirectoryException('不能覆盖其他下载数据集的管理标识');
      }
      return;
    }
    await _writeNew(
      File(p.join(directory.path, markerName)),
      utf8.encode(
        jsonEncode({'version': 1, 'storeId': storeId, 'planId': ?planId}),
      ),
    );
  }

  Future<void> _checkTarget(
    Directory directory,
    OfflineDirectoryPlan plan, {
    required bool allowOwned,
  }) async {
    final marker = await _readMarker(directory);
    if (marker != null &&
        (!allowOwned ||
            marker['storeId'] != plan.storeId ||
            marker['planId'] != plan.id)) {
      throw const OfflineDirectoryException('目标目录已被使用，请选择一个新的专用空目录');
    }
    await for (final entity in directory.list(followLinks: false)) {
      final name = p.basename(entity.path);
      if (name == '.lock') continue;
      if (!allowOwned || marker == null) {
        throw const OfflineDirectoryException('目标目录包含现有文件，不能将其认领为离线目录');
      }
      if (entity is Link) throw const OfflineDirectoryException('目标目录包含符号链接');
    }
  }

  Future<void> _probe(Directory directory) async {
    final probe = File(p.join(directory.path, '.tuneberth-probe-${_newId()}'));
    final renamed = File('${probe.path}.renamed');
    try {
      await _writeNew(probe, [84, 117, 110, 101]);
      final reopened = await probe.readAsBytes();
      if (reopened.length != 4 || reopened[0] != 84) {
        throw const FileSystemException('离线目录读回失败');
      }
      await probe.rename(renamed.path);
      await renamed.delete();
    } finally {
      if (await probe.exists()) await probe.delete();
      if (await renamed.exists()) await renamed.delete();
    }
  }

  Future<_DirectorySnapshot> _snapshot(
    Directory directory, {
    required bool allowEmpty,
    bool verifyCompleted = true,
  }) async {
    final file = File(p.join(directory.path, 'manifest.json'));
    final type = await FileSystemEntity.type(file.path, followLinks: false);
    if (type == FileSystemEntityType.notFound) {
      if (!allowEmpty) throw const OfflineDirectoryException('源离线索引缺失');
      // Legacy virgin stores contain no indexed rows, but strict orphan bodies
      // are still accounted for and copied by the inventory.
      return _DirectorySnapshot('{"version":1,"entries":[]}', [], []);
    }
    if (type != FileSystemEntityType.file ||
        await file.length() > 16 * 1024 * 1024) {
      throw const OfflineDirectoryException('源离线索引不可读或超过容量上限');
    }
    final payload = await file.readAsString();
    Object? raw;
    try {
      raw = jsonDecode(payload);
    } on FormatException {
      throw const OfflineDirectoryException('离线索引损坏，请保留原目录并恢复索引');
    }
    if (raw is! Map ||
        (raw['version'] != 1 && raw['version'] != 2) ||
        raw['entries'] is! List ||
        (raw['entries'] as List).length > 20000) {
      throw const OfflineDirectoryException('离线索引格式不受支持');
    }
    final legacy = raw['version'] == 1;
    var intentCounter = 0;
    var executionCounter = 0;
    if (!legacy) {
      final manifest = raw;
      int counter(String key) {
        final value = manifest[key];
        if (!_validCounter(value)) {
          throw const OfflineDirectoryException('离线索引计数无效，迁移已停止');
        }
        return value as int;
      }

      intentCounter = counter('intentCounter');
      executionCounter = counter('executionCounter');
      final scheduleRevision = counter('scheduleRevision');
      final scheduleAcknowledgedRevision = counter(
        'scheduleAcknowledgedRevision',
      );
      if (scheduleRevision == 0 ||
          scheduleAcknowledgedRevision > scheduleRevision) {
        throw const OfflineDirectoryException('离线调度修订无效，迁移已停止');
      }
    }
    final entries = <OfflineDownload>[];
    final ids = <String>{};
    final intentRevisions = <int>{};
    final queueOrdinals = <int>{};
    for (final record in raw['entries'] as List) {
      final entry = _decode(record, directory, legacy: legacy);
      if (!ids.add(entry.id)) {
        throw const OfflineDirectoryException('离线索引存在重复身份');
      }
      if (!legacy &&
          (entry.intentRevision > intentCounter ||
              entry.queueOrdinal > intentCounter ||
              entry.executionAttempt > executionCounter ||
              (entry.intentRevision > 0 &&
                  !intentRevisions.add(entry.intentRevision)) ||
              (entry.queueOrdinal > 0 &&
                  !queueOrdinals.add(entry.queueOrdinal)))) {
        throw const OfflineDirectoryException('离线任务修订或队列身份无效，迁移已停止');
      }
      entries.add(entry);
      if (entry.isComplete && verifyCompleted) {
        final body = File(entry.filePath);
        if (!_sha1.hasMatch(entry.contentSha1) ||
            await FileSystemEntity.type(body.path, followLinks: false) !=
                FileSystemEntityType.file ||
            await body.length() != entry.receivedBytes ||
            (await sha1.bind(body.openRead()).first).toString().toLowerCase() !=
                entry.contentSha1.toLowerCase()) {
          throw const OfflineDirectoryException('已完成离线正文校验失败，请保留源目录并重新下载损坏歌曲');
        }
      }
      if (entry.promotion != null && verifyCompleted) {
        // A prepared body is not a published catalog copy. Nevertheless its
        // recovery evidence must survive the directory transaction, including
        // size-only downloads that have no resumable HTTP checkpoint.
        await _verifiedPromotionBodies(entry);
      }
    }
    return _DirectorySnapshot(payload, entries, [
      for (final e in entries)
        if (_sha1.hasMatch(e.contentSha1)) e.localTrack,
    ]);
  }

  static bool _validCounter(Object? value) =>
      value is int &&
      value >= 0 &&
      value <= OfflineDownload.maximumAuthorizationGeneration;

  OfflineDownload _decode(
    Object? raw,
    Directory directory, {
    required bool legacy,
  }) {
    if (raw is! Map ||
        raw['id'] is! String ||
        !_cacheId.hasMatch(raw['id'] as String) ||
        raw['account'] is! String ||
        (raw['account'] as String).isEmpty ||
        (raw['authorizationGeneration'] != null &&
            (raw['authorizationGeneration'] is! int ||
                (raw['authorizationGeneration'] as int) <= 0 ||
                (raw['authorizationGeneration'] as int) >
                    OfflineDownload.maximumAuthorizationGeneration)) ||
        raw['track'] is! Map ||
        raw['received'] is! int ||
        (raw['received'] as int) < 0 ||
        raw['total'] is! int ||
        (raw['total'] as int) < 0 ||
        raw['sha1'] is! String ||
        (raw.containsKey('systemInterrupted') &&
            (raw['systemInterrupted'] is! bool ||
                (raw['systemInterrupted'] == true &&
                    raw['status'] != 'queued'))) ||
        (raw['status'] == 'completed' &&
            !_sha1.hasMatch(raw['sha1'] as String)) ||
        !OfflineDownloadStatus.values.any((e) => e.name == raw['status'])) {
      throw const OfflineDirectoryException('离线索引包含无效记录，迁移已停止');
    }
    final meta = raw['track'] as Map;
    String text(String key) => meta[key] is String ? meta[key] as String : '';
    int number(String key) => meta[key] is int ? meta[key] as int : 0;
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
      duration: meta['durationMs'] is int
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
      metadataLoaded: meta['metadataLoaded'] == true,
    );
    final id = sha256
        .convert(
          utf8.encode(
            jsonEncode([
              raw['account'],
              track.id,
              track.sha1.trim().toLowerCase(),
              track.fileSize,
              track.modifiedAt,
            ]),
          ),
        )
        .toString();
    if (track.id.isEmpty || id != raw['id']) {
      throw const OfflineDirectoryException('离线索引身份校验失败');
    }
    final ext =
        RegExp(r'^[a-z0-9]{1,8}$').hasMatch(track.extension.toLowerCase())
        ? track.extension.toLowerCase()
        : 'audio';
    final OfflinePromotion? promotion;
    try {
      promotion = OfflinePromotion.decode(
        raw['promotion'],
        expectedSize: track.fileSize,
        expectedSha1: track.sha1,
      );
      if (promotion != null && raw['status'] == 'completed') {
        throw const FormatException('Completed entry still has a promotion');
      }
    } on FormatException {
      throw const OfflineDirectoryException('离线完成恢复记录无效，迁移已停止');
    }
    final status = OfflineDownloadStatus.values.firstWhere(
      (e) => e.name == raw['status'],
    );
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
      if (parsedIntent == null ||
          !_validCounter(raw['intentRevision']) ||
          !_validCounter(raw['queueOrdinal']) ||
          !_validCounter(raw['executionAttempt'])) {
        throw const OfflineDirectoryException('离线任务意图无效，迁移已停止');
      }
      intent = parsedIntent;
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
        throw const OfflineDirectoryException('离线任务意图与执行状态不一致，迁移已停止');
      }
    }
    return OfflineDownload(
      id: id,
      accountId: raw['account'] as String,
      authorizationGeneration: raw['authorizationGeneration'] as int?,
      track: track,
      status: status,
      intent: intent,
      intentRevision: intentRevision,
      queueOrdinal: queueOrdinal,
      executionAttempt: executionAttempt,
      filePath: p.join(directory.path, '$id.$ext'),
      receivedBytes: raw['received'] as int,
      totalBytes: raw['total'] as int,
      contentSha1: raw['sha1'] as String,
      promotion: promotion,
      systemInterrupted: raw['systemInterrupted'] == true,
    );
  }

  /// Run while the directory lease excludes every writer. Never infer trust
  /// from a journal alone, and never follow a file link while migrating it.
  Future<Map<String, int>> _verifiedPromotionBodies(
    OfflineDownload entry,
  ) async {
    final promotion = entry.promotion!;
    final found = <String, int>{};
    for (final path in [entry.filePath, '${entry.filePath}.part']) {
      final type = await FileSystemEntity.type(path, followLinks: false);
      if (type == FileSystemEntityType.notFound) continue;
      if (type != FileSystemEntityType.file) {
        throw const OfflineDirectoryException('待完成离线正文包含链接或非文件实体');
      }
      final body = File(path);
      if (await body.length() == promotion.size &&
          (await sha1.bind(body.openRead()).first).toString() ==
              promotion.sha1) {
        found[p.basename(path)] = promotion.size;
      }
    }
    if (found.isEmpty) {
      throw const OfflineDirectoryException('待完成离线正文校验失败，请保留源目录并重试下载');
    }
    return found;
  }

  Future<List<Map<String, Object?>>> _inventory(
    Directory source,
    _DirectorySnapshot snapshot,
  ) async {
    final files = <Map<String, Object?>>[];
    final partialEntries = {
      for (final e in snapshot.entries)
        if (!e.isComplete) '${p.basename(e.filePath)}.part': e,
    };
    final validParts = <String, int>{};
    for (final item in partialEntries.entries) {
      final part = File(p.join(source.path, item.key));
      if (item.value.promotion != null) {
        final verified = await _verifiedPromotionBodies(item.value);
        final size = verified[item.key];
        if (size != null) {
          validParts[item.key] = size;
          // Prepared full-file proof supersedes Range checkpoint metadata.
          // A stale sidecar is copied as recovery material, not made trusted.
          continue;
        }
      }
      final metadata = File('${part.path}.resume.json');
      if (await part.exists() && await metadata.exists()) {
        validParts[item.key] = await _verifiedPrefix(
          part,
          metadata,
          item.value,
        );
      }
    }
    await for (final entity in source.list(followLinks: false)) {
      final name = p.basename(entity.path);
      if (name == '.lock' || name == markerName || name == 'manifest.json') {
        continue;
      }
      if (!_body.hasMatch(name) &&
          !_partial.hasMatch(name) &&
          !_backup.hasMatch(name) &&
          name != 'manifest.json.tmp') {
        continue;
      }
      if (entity is! File) {
        throw const OfflineDirectoryException('源受管理文件包含符号链接或非文件实体');
      }
      final partName = name.replaceFirst(
        RegExp(r'\.resume\.json(?:\.tmp)?$'),
        '',
      );
      final trustedPartial =
          validParts.containsKey(partName) &&
          !name.endsWith('.tmp') &&
          (name == partName || partialEntries[partName]?.promotion == null);
      final recovery =
          _partial.hasMatch(name) && !trustedPartial ||
          name == 'manifest.json.tmp';
      final size = validParts[name] ?? await entity.length();
      final digest = (await sha256.bind(entity.openRead(0, size)).first)
          .toString();
      files.add({
        'name': name,
        'destination': recovery ? p.join('migration-recovery', name) : name,
        'size': size,
        'sha256': digest,
      });
      if (recovery) snapshot.recoveryFiles++;
    }
    return files;
  }

  Future<int> _verifiedPrefix(
    File part,
    File metadata,
    OfflineDownload entry,
  ) async {
    if (await FileSystemEntity.type(part.path, followLinks: false) !=
            FileSystemEntityType.file ||
        await FileSystemEntity.type(metadata.path, followLinks: false) !=
            FileSystemEntityType.file ||
        await metadata.length() > 384 * 1024) {
      throw const OfflineDirectoryException('断点检查点不是安全的原生文件');
    }
    Object? raw;
    try {
      raw = jsonDecode(await metadata.readAsString());
    } on FormatException {
      throw const OfflineDirectoryException('断点检查点损坏，迁移已停止');
    }
    if (raw is! Map ||
        raw['version'] != 1 ||
        raw['id'] != entry.id ||
        raw['received'] is! int ||
        (raw['received'] as int) <= 0 ||
        (raw['received'] as int) > 16 * 1024 * 1024 * 1024 ||
        raw['total'] is! int ||
        (raw['total'] as int) < 0 ||
        ((raw['total'] as int) > 0 &&
            (raw['received'] as int) > (raw['total'] as int)) ||
        (entry.track.fileSize > 0 && raw['total'] != entry.track.fileSize) ||
        (!_sha1.hasMatch(entry.track.sha1.trim()) &&
            OfflineResumeValidator.decode(raw['validator']) == null) ||
        raw['blocks'] is! List ||
        raw['tail'] is! String) {
      throw const OfflineDirectoryException('断点检查点字段无效，迁移已停止');
    }
    final received = raw['received'] as int;
    final blocks = raw['blocks'] as List;
    final tail = raw['tail'] as String;
    if (blocks.length != received ~/ OfflinePartialFile.blockBytes ||
        blocks.any((e) => e is! String || !_sha256.hasMatch(e)) ||
        (received % OfflinePartialFile.blockBytes == 0
            ? tail.isNotEmpty
            : !_sha256.hasMatch(tail)) ||
        await part.length() < received) {
      throw const OfflineDirectoryException('断点检查点长度不一致');
    }
    final reader = await part.open();
    try {
      var offset = 0;
      var index = 0;
      while (offset < received) {
        final count = min(OfflinePartialFile.blockBytes, received - offset);
        final bytes = await reader.read(count);
        final expected = count == OfflinePartialFile.blockBytes
            ? blocks[index++]
            : tail;
        if (bytes.length != count ||
            sha256.convert(bytes).toString() != expected) {
          throw const OfflineDirectoryException('断点音频块校验失败，源文件已保留');
        }
        offset += count;
      }
    } finally {
      await reader.close();
    }
    return received;
  }

  List<Map> _files(Map<String, dynamic> state) {
    final files = state['files'];
    if (files is! List || files.length > 100000) {
      throw const OfflineDirectoryException('迁移清单损坏');
    }
    return [for (final raw in files) _validateFile(raw)];
  }

  Map _validateFile(Object? raw) {
    if (raw is! Map ||
        raw['name'] is! String ||
        p.basename(raw['name'] as String) != raw['name'] ||
        raw['destination'] is! String ||
        raw['size'] is! int ||
        (raw['size'] as int) < 0 ||
        raw['sha256'] is! String ||
        !_sha256.hasMatch(raw['sha256'] as String)) {
      throw const OfflineDirectoryException('迁移文件清单无效');
    }
    final name = raw['name'] as String;
    final destination = raw['destination'] as String;
    if ((!_body.hasMatch(name) &&
            !_partial.hasMatch(name) &&
            !_backup.hasMatch(name) &&
            name != 'manifest.json.tmp') ||
        (destination != name &&
            destination != p.join('migration-recovery', name))) {
      throw const OfflineDirectoryException('迁移清单包含不受管理的路径');
    }
    return raw;
  }

  Future<void> _copyInventory(
    Directory source,
    Directory target,
    Map<String, dynamic> state,
  ) async {
    for (final item in _files(state)) {
      final input = File(p.join(source.path, item['name'] as String));
      final destination = File(
        p.join(target.path, item['destination'] as String),
      );
      final size = item['size'] as int;
      final expected = item['sha256'];
      if (await _matches(destination, size, expected)) continue;
      final destinationType = await FileSystemEntity.type(
        destination.path,
        followLinks: false,
      );
      if (destinationType != FileSystemEntityType.notFound) {
        throw const OfflineDirectoryException('目标文件与迁移清单冲突，未覆盖任何现有文件');
      }
      await OfflineDirectoryLease.canonicalize(
        destination.parent,
        allowMissing: true,
      );
      await destination.parent.create(recursive: true);
      final temporary = File(
        '${destination.path}.migration-${(state['plan'] as Map)['id']}.tmp',
      );
      final type = await FileSystemEntity.type(
        temporary.path,
        followLinks: false,
      );
      if (type != FileSystemEntityType.notFound &&
          type != FileSystemEntityType.file) {
        throw const OfflineDirectoryException('迁移临时路径不安全');
      }
      final writer = await temporary.open(mode: FileMode.write);
      var copied = 0;
      try {
        await for (final chunk in input.openRead(0, size)) {
          await writer.writeFrom(chunk);
          copied += chunk.length;
        }
        await writer.flush();
      } finally {
        await writer.close();
      }
      await onStage?.call('fileFlushed');
      if (copied != size || !await _matches(temporary, size, expected)) {
        throw const OfflineDirectoryException('迁移副本校验失败，源文件未改变');
      }
      await temporary.rename(destination.path);
      await onStage?.call('filePublished');
    }
  }

  Future<bool> _matches(File file, int size, Object? digest) async =>
      await FileSystemEntity.type(file.path, followLinks: false) ==
          FileSystemEntityType.file &&
      await file.length() == size &&
      (await sha256.bind(file.openRead()).first).toString() == digest;

  Future<void> _verifyInventory(
    Directory target,
    Map<String, dynamic> state,
  ) async {
    for (final item in _files(state)) {
      final file = File(p.join(target.path, item['destination'] as String));
      await OfflineDirectoryLease.canonicalize(file.parent);
      if (!await _matches(file, item['size'] as int, item['sha256'])) {
        throw const OfflineDirectoryException('迁移目标完整性校验失败');
      }
    }
  }

  Future<void> _checkOwnedContents(
    Directory target,
    Map<String, dynamic> state,
  ) async {
    final plan = OfflineDirectoryPlan.fromJson(state['plan']);
    final allowed = <String>{'.lock', markerName, 'manifest.json'};
    for (final item in _files(state)) {
      final name = item['destination'] as String;
      allowed.add(p.normalize(name));
      allowed.add(p.normalize('$name.migration-${plan.id}.tmp'));
    }
    await for (final entity in target.list(
      recursive: true,
      followLinks: false,
    )) {
      final relative = p.normalize(p.relative(entity.path, from: target.path));
      if (entity is Directory && relative == 'migration-recovery') continue;
      if (entity is! File || !allowed.contains(relative)) {
        throw const OfflineDirectoryException('目标目录出现不属于当前迁移清单的文件，已停止覆盖');
      }
    }
  }

  Future<void> _publishManifest(Directory directory, String payload) async {
    final file = File(p.join(directory.path, 'manifest.json'));
    if (await file.exists()) {
      if (await file.readAsString() != payload) {
        throw const OfflineDirectoryException('目标已有不同的离线索引');
      }
      return;
    }
    await _writeNew(file, utf8.encode(payload));
  }

  Future<void> _writeNew(File file, List<int> bytes) async {
    final temp = File('${file.path}.${_newId()}.tmp');
    if (await FileSystemEntity.type(file.path, followLinks: false) !=
        FileSystemEntityType.notFound) {
      throw const OfflineDirectoryException('目标文件已存在');
    }
    try {
      await temp.writeAsBytes(bytes, flush: true);
      await temp.rename(file.path);
    } finally {
      if (await temp.exists()) await temp.delete();
    }
  }
}

final class _DirectorySnapshot {
  _DirectorySnapshot(this.manifest, this.entries, this.tracks);
  final String manifest;
  final List<OfflineDownload> entries;
  final List<MusicTrack> tracks;
  int recoveryFiles = 0;
}

/// Immutable checksummed generations avoid an overwrite window (including on
/// Windows). A torn temporary write is ignored; a published corrupt generation
/// is never interpreted as an empty/new store. Journal payloads contain only
/// IDs, paths, lengths and digests, never cloud authorization or playback URLs.
final class _DirectoryJournal {
  _DirectoryJournal(this.directory);
  final Directory directory;
  int _generation = 0;

  Future<Map<String, dynamic>?> read() async {
    final files = <File>[];
    await for (final entity in directory.list(followLinks: false)) {
      if (RegExp(r'^journal-\d{12}\.json$').hasMatch(p.basename(entity.path))) {
        if (entity is! File) {
          throw const OfflineDirectoryException('离线迁移恢复日志不安全');
        }
        files.add(entity);
      }
    }
    if (files.isEmpty) return null;
    files.sort((a, b) => a.path.compareTo(b.path));
    Map<String, dynamic>? last;
    for (final file in files) {
      if (await file.length() > 32 * 1024 * 1024) {
        throw const OfflineDirectoryException('离线迁移日志过大');
      }
      Object? raw;
      try {
        raw = jsonDecode(await file.readAsString());
      } on FormatException {
        throw const OfflineDirectoryException('离线迁移恢复日志损坏，请保留两端目录');
      }
      if (raw is! Map ||
          raw['version'] != 1 ||
          raw['generation'] != _generation + 1 ||
          raw['payload'] is! String ||
          raw['sha256'] !=
              sha256
                  .convert(utf8.encode(raw['payload'] as String))
                  .toString()) {
        throw const OfflineDirectoryException('离线迁移恢复日志校验失败');
      }
      final decoded = jsonDecode(raw['payload'] as String);
      if (decoded is! Map<String, dynamic> ||
          !const [
            'preparing',
            'ready',
            'catalogIntent',
            'catalogUpdated',
            'activeIntent',
            'activeUpdated',
            'managerOpening',
            'managerConfirmed',
            'committed',
            'rollbackIntent',
            'rolledBack',
            'sourceResumed',
            'abandoned',
          ].contains(decoded['phase'])) {
        throw const OfflineDirectoryException('离线迁移恢复阶段无效');
      }
      OfflineDirectoryPlan.fromJson(decoded['plan']);
      _generation++;
      last = decoded;
    }
    return last;
  }

  Future<void> write(Map<String, dynamic> state) async {
    final payload = jsonEncode(state);
    final next = _generation + 1;
    final file = File(
      p.join(
        directory.path,
        'journal-${next.toString().padLeft(12, '0')}.json',
      ),
    );
    final temp = File('${file.path}.tmp');
    if (await file.exists()) {
      throw const OfflineDirectoryException('离线迁移日志写入冲突');
    }
    final temporaryType = await FileSystemEntity.type(
      temp.path,
      followLinks: false,
    );
    if (temporaryType != FileSystemEntityType.notFound &&
        temporaryType != FileSystemEntityType.file) {
      throw const OfflineDirectoryException('离线迁移临时日志不是安全文件');
    }
    await temp.writeAsString(
      jsonEncode({
        'version': 1,
        'generation': next,
        'payload': payload,
        'sha256': sha256.convert(utf8.encode(payload)).toString(),
      }),
      flush: true,
    );
    await temp.rename(file.path);
    _generation = next;
  }
}
