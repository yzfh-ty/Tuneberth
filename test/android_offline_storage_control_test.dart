import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/core/owner/owner_rpc.dart';
import 'package:tuneberth/core/owner/owner_storage.dart';
import 'package:tuneberth/features/offline/data/android_offline_storage_coordinator.dart';
import 'package:tuneberth/features/offline/domain/android_offline_storage.dart';
import 'package:tuneberth/features/offline/domain/offline_media_store.dart';

const _native = OfflineNativeStore(
  treeUri: 'content://provider/tree/music',
  rootUri: 'content://provider/tree/music/document/root',
  markerUri: 'content://provider/tree/music/document/marker',
  storeId: '11111111111111111111111111111111',
  grantPersistedAtMillis: 100,
);

void main() {
  late Directory directory;
  late AndroidOfflineStorageCoordinator coordinator;
  var failBeforeCommit = false;
  var failAfterCommit = false;
  var migrations = 0;
  setUp(() async {
    directory = await Directory.systemTemp.createTemp('storage-control-');
    failBeforeCommit = false;
    failAfterCommit = false;
    migrations = 0;
    coordinator = AndroidOfflineStorageCoordinator(
      bootId: 'owner',
      controlDirectory: directory,
      verifyStore: (_) async {},
      migrate: (_, target, commit) async {
        migrations++;
        if (failBeforeCommit) throw StateError('Partial provider copy');
        await commit(target);
        if (failAfterCommit) throw StateError('Lost migration acknowledgement');
      },
    );
    await coordinator.initialize();
    coordinator.setRecoveryBlocked(false);
    await coordinator.refresh();
  });
  tearDown(() async {
    await coordinator.close();
    await directory.delete(recursive: true);
  });

  Future<AndroidOfflineStorageSnapshot> plan() => coordinator.plan(
    expectedRevision: coordinator.snapshot.revision,
    expectedGeneration: coordinator.snapshot.storageGeneration,
    targetStore: _native,
  );

  Future<AndroidOfflineStorageSnapshot> apply() => coordinator.apply(
    expectedRevision: coordinator.snapshot.revision,
    expectedGeneration: coordinator.snapshot.storageGeneration,
    planId: coordinator.pendingPlan!.id,
  );

  test(
    'a saved plan keeps the old store open and CAS rejects stale commands',
    () async {
      final before = coordinator.snapshot;
      final planned = await plan();
      expect(planned.active, isNull);
      expect(planned.recoveryRequired, isFalse);
      expect(planned.health, AndroidOfflineStorageHealth.ready);
      await expectLater(
        coordinator.cancel(
          expectedRevision: before.revision,
          expectedGeneration: before.storageGeneration,
          planId: planned.pending!.id,
        ),
        throwsA(isA<AndroidOfflineStorageException>()),
      );
      final cancelled = await coordinator.cancel(
        expectedRevision: planned.revision,
        expectedGeneration: planned.storageGeneration,
        planId: planned.pending!.id,
      );
      expect(cancelled.pending, isNull);
      expect(migrations, 0);
    },
  );

  test('partial migration is persisted before I/O and cannot be cancelled or unfenced', () async {
    final planned = await plan();
    failBeforeCommit = true;
    await expectLater(apply(), throwsStateError);
    expect(coordinator.snapshot.recoveryRequired, isTrue);
    expect(
      coordinator.snapshot.health,
      AndroidOfflineStorageHealth.recoveryRequired,
    );
    coordinator.setRecoveryBlocked(false);
    expect(coordinator.snapshot.recoveryRequired, isTrue);
    final disk = jsonDecode(
      await File('${directory.path}/android-offline-storage.json')
          .readAsString(),
    ) as Map;
    expect(disk['migrationStarted'], isTrue);
    expect(disk['pending']['id'], planned.pending!.id);
    await expectLater(
      coordinator.cancel(
        expectedRevision: coordinator.snapshot.revision,
        expectedGeneration: coordinator.snapshot.storageGeneration,
        planId: planned.pending!.id,
      ),
      throwsA(isA<AndroidOfflineStorageException>()),
    );
    await coordinator.close();
    coordinator = AndroidOfflineStorageCoordinator(
      bootId: 'new-boot',
      controlDirectory: directory,
      verifyStore: (_) async {},
      migrate: (_, target, commit) => commit(target),
    );
    await coordinator.initialize();
    expect(coordinator.recoveryRequired, isTrue);
    await coordinator.recoverAtColdStartup();
    coordinator.setRecoveryBlocked(false);
    expect(coordinator.snapshot.pending, isNull);
    expect(coordinator.snapshot.active!.nativeStore, _native);
    expect(coordinator.snapshot.recoveryRequired, isFalse);
  });

  test(
    'retry after active commit uses current revision and retains exact plan',
    () async {
      final planned = await plan();
      failAfterCommit = true;
      await expectLater(apply(), throwsStateError);
      final partial = coordinator.snapshot;
      expect(partial.active, planned.pending!.target);
      expect(partial.storageGeneration, planned.pending!.targetGeneration);
      expect(partial.recoveryRequired, isTrue);
      await expectLater(
        coordinator.apply(
          expectedRevision: planned.revision,
          expectedGeneration: planned.storageGeneration,
          planId: planned.pending!.id,
        ),
        throwsA(isA<AndroidOfflineStorageException>()),
      );
      failAfterCommit = false;
      await coordinator.refresh();
      final completed = await apply();
      expect(completed.pending, isNull);
      expect(completed.recoveryRequired, isFalse);
      expect(migrations, 2);
      completed.toJson();
    },
  );

  test('configuration read failure blocks mutation, preserving last known location', () async {
    await File('${directory.path}/android-offline-storage.json')
        .writeAsString('{broken');
    await coordinator.refresh();
    expect(coordinator.snapshot.configurationValid, isFalse);
    expect(coordinator.recoveryRequired, isTrue);
    await expectLater(plan(), throwsA(isA<AndroidOfflineStorageException>()));
  });

  test('same-root reauthorization advances generation without retaining duplicate roots', () async {
    await plan();
    await apply();
    final renewed = OfflineNativeStore(
      treeUri: _native.treeUri,
      rootUri: _native.rootUri,
      markerUri: _native.markerUri,
      storeId: _native.storeId,
      grantPersistedAtMillis: 200,
    );
    await coordinator.plan(
      expectedRevision: coordinator.snapshot.revision,
      expectedGeneration: coordinator.snapshot.storageGeneration,
      targetStore: renewed,
    );
    final changed = await apply();
    expect(changed.storageGeneration, 3);
    expect(changed.active!.nativeStore, renewed);
    expect(changed.retained, isEmpty);
  });

  test('started-plan grant recovery persists new grant without changing journal identity', () async {
    final planned = await plan();
    failBeforeCommit = true;
    await expectLater(apply(), throwsStateError);
    final renewed = OfflineNativeStore(
      treeUri: _native.treeUri,
      rootUri: _native.rootUri,
      markerUri: _native.markerUri,
      storeId: _native.storeId,
      grantPersistedAtMillis: 200,
    );
    final repaired = await coordinator.reauthorize(
      expectedRevision: coordinator.snapshot.revision,
      expectedGeneration: coordinator.snapshot.storageGeneration,
      planId: planned.pending!.id,
      renewedStores: [renewed],
    );
    expect(repaired.pending!.toJson(), planned.pending!.toJson());
    expect(repaired.recoveryRequired, isTrue);
    expect(coordinator.effectiveNativeStore(_native), renewed);
    final disk = jsonDecode(
      await File('${directory.path}/android-offline-storage.json')
          .readAsString(),
    ) as Map;
    expect((disk['grantOverrides'] as List).single, renewed.toJson());
    failBeforeCommit = false;
    await apply();
    expect(coordinator.activeDescriptor!.nativeStore, _native);
    expect(coordinator.effectiveNativeStore(_native), renewed);
    await coordinator.close();
    coordinator = AndroidOfflineStorageCoordinator(
      bootId: 'new',
      controlDirectory: directory,
      verifyStore: (_) async {},
      migrate: (_, target, commit) => commit(target),
    );
    await coordinator.initialize();
    expect(coordinator.snapshot.configurationValid, isTrue);
    expect(coordinator.effectiveNativeStore(_native), renewed);
    coordinator.setRecoveryBlocked(false);
    final nextGrant = OfflineNativeStore(
      treeUri: _native.treeUri,
      rootUri: _native.rootUri,
      markerUri: _native.markerUri,
      storeId: _native.storeId,
      grantPersistedAtMillis: 300,
    );
    final next = await coordinator.plan(
      expectedRevision: coordinator.snapshot.revision,
      expectedGeneration: coordinator.snapshot.storageGeneration,
      targetStore: nextGrant,
    );
    expect(coordinator.effectiveNativeStore(_native), renewed);
    await coordinator.cancel(
      expectedRevision: next.revision,
      expectedGeneration: next.storageGeneration,
      planId: next.pending!.id,
    );
    expect(coordinator.effectiveNativeStore(_native), renewed);
    await coordinator.plan(
      expectedRevision: coordinator.snapshot.revision,
      expectedGeneration: coordinator.snapshot.storageGeneration,
      targetStore: nextGrant,
    );
    await apply();
    expect(coordinator.effectiveNativeStore(_native), nextGrant);
  });

  test('snapshot and plan reject floating versions and incompatible recovery flags', () async {
    final planned = await plan();
    final record = planned.toJson();
    expect(
      () => AndroidOfflineStorageSnapshot.fromJson({...record, 'version': 1.0}),
      throwsFormatException,
    );
    expect(
      () => AndroidOfflineStoragePlan.fromJson({
        ...planned.pending!.toJson(),
        'version': 1.0,
      }),
      throwsFormatException,
    );
    expect(
      () => AndroidOfflineStorageSnapshot.fromJson({
        ...record,
        'active': planned.pending!.target!.toJson(),
        'storageGeneration': planned.pending!.targetGeneration,
      }),
      throwsFormatException,
    );
  });

  test('device duplicate ledger shares an accepted command and rejects changed payload', () async {
    final handler = OwnerStorageHandler(
      coordinator: coordinator,
      applyMaintenance: (_, _, _, _, _) => throw StateError('Unexpected apply'),
      emit: (_) {},
    );
    addTearDown(handler.close);
    const context = OwnerCallContext(
      connectionId: 'ui',
      requestId: 1,
      isCancelled: _notCancelled,
      progress: _progress,
    );
    final payload = <String, Object?>{
      'commandId': 'storage:22222222222222222222222222222222:1',
      'bootId': 'owner',
      'expectedRevision': coordinator.snapshot.revision,
      'expectedGeneration': coordinator.snapshot.storageGeneration,
      'targetStore': _native.toJson(),
    };
    final first = handler.handle('storage.plan', payload, context);
    final duplicate = handler.handle('storage.plan', payload, context);
    expect(identical(first, duplicate), isTrue);
    expect(await first, await duplicate);
    await expectLater(
      handler.handle('storage.plan', {
        ...payload,
        'targetStore': null,
      }, context),
      throwsA(isA<OwnerProtocolException>()),
    );
    expect(coordinator.snapshot.revision, 2);
  });
}

bool _notCancelled() => false;
void _progress(Map<String, Object?> _) {}
