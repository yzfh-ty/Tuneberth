import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tuneberth/core/auth/auth_tokens.dart';
import 'package:tuneberth/core/auth/token_store.dart';
import 'package:tuneberth/core/owner/android_owner_runtime.dart';
import 'package:tuneberth/core/owner/owner_client.dart';
import 'package:tuneberth/core/owner/owner_maintenance.dart';
import 'package:tuneberth/core/owner/owner_rpc.dart';
import 'package:tuneberth/core/owner/owner_storage.dart';
import 'package:tuneberth/core/storage/music_database.dart';
import 'package:tuneberth/features/offline/data/offline_media_store.dart';
import 'package:tuneberth/features/offline/domain/android_offline_storage.dart';

const _native = OfflineNativeStore(
  treeUri: 'content://provider/tree/music',
  rootUri: 'content://provider/tree/music/document/root',
  markerUri: 'content://provider/tree/music/document/marker',
  storeId: '11111111111111111111111111111111',
  grantPersistedAtMillis: 100,
);

final class _Tokens implements AuthorizationTokenStore {
  final restoring = Completer<void>();
  final resume = Completer<void>();
  @override
  int? get authorizationGeneration => 1;
  @override
  Future<AuthTokens?> read() async {
    restoring.complete();
    await resume.future;
    return null;
  }

  @override
  Future<void> write(AuthTokens value) async {}
  @override
  Future<void> clear() async {}
  @override
  Future<void> beginReplacement() async {}
  @override
  Future<void> observeForReplacement() async {}
}

final class _Store implements OfflineMediaStore {
  _Store(this.descriptor, this.available, {this.closeFailure});
  @override
  final OfflineMediaStoreDescriptor descriptor;
  final bool Function() available;
  final bool Function()? closeFailure;
  int closeCalls = 0;
  @override
  Future<OfflineMediaStoreHealth> health() async =>
      OfflineMediaStoreHealth(available: available());
  @override
  Future<void> close() async {
    closeCalls++;
    if (closeFailure?.call() == true) {
      throw StateError('Unconfirmed verification store cleanup');
    }
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Unexpected media operation ${invocation.memberName}');
}

final class _Transport implements OwnerTransport {
  _Transport(this.owner, this.directory);
  final AndroidOwnerRuntime owner;
  final Directory directory;
  @override
  Stream<String> get events => const Stream.empty();
  @override
  Stream<void> get disconnects => const Stream.empty();
  @override
  Future<OwnerHandshake> attach() async => OwnerHandshake(
    bootId: owner.bootId,
    connectionId: 'ui',
    filesPath: directory.path,
    cachePath: directory.path,
  );
  @override
  Future<String> exchange(String frame) => owner.server.exchange('ui', frame);
  @override
  Future<void> detach() => owner.detachConnection('ui');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const runtimeChannel = MethodChannel('tuneberth/owner_runtime');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late Directory directory;
  late AndroidOwnerRuntime owner;
  late OwnerClient rpc;
  late OwnerStorageClient storage;
  late _Tokens tokens;
  late List<MethodCall> nativeCalls;
  var storeAvailable = true;
  var failVerifierClose = false;
  late List<_Store> stores;
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    nativeCalls = [];
    messenger.setMockMethodCallHandler(runtimeChannel, (call) async {
      nativeCalls.add(call);
      return null;
    });
    storeAvailable = true;
    failVerifierClose = false;
    stores = [];
    directory = await Directory.systemTemp.createTemp('owner-storage-');
    tokens = _Tokens();
    owner = await AndroidOwnerRuntime.open(
      bootId: 'owner',
      directory: directory,
      tokenStore: tokens,
      createMediaStore: (descriptor) async {
        final store = _Store(
          descriptor,
          () => storeAvailable,
          closeFailure: () =>
              descriptor.storageGeneration == 1 && failVerifierClose,
        );
        stores.add(store);
        return store;
      },
    );
    rpc = OwnerClient(transport: _Transport(owner, directory));
    storage = OwnerStorageClient(rpc: rpc);
  });
  tearDown(() async {
    failVerifierClose = false;
    if (!tokens.resume.isCompleted) tokens.resume.complete();
    await storage.close();
    await rpc.close();
    await owner.close();
    await directory.delete(recursive: true);
    messenger.setMockMethodCallHandler(runtimeChannel, null);
  });

  test('device controls can read and plan while account restoration remains pending', () async {
    owner.startRestoration();
    await tokens.restoring.future;
    final state = await storage.snapshot().timeout(const Duration(seconds: 2));
    final planned = await storage
        .plan(expected: state, targetStore: _native)
        .timeout(const Duration(seconds: 2));
    expect(owner.account.isConnected, isFalse);
    expect(planned.pending, isNotNull);
    expect(planned.recoveryRequired, isFalse);
    expect(tokens.resume.isCompleted, isFalse);
    await storage.cancel(expected: planned, planId: planned.pending!.id);
  });

  test('failed temporary verifier cleanup is retained and retried before another factory', () async {
    failVerifierClose = true;
    final before = await storage.snapshot();
    await expectLater(
      storage.plan(expected: before, targetStore: _native),
      throwsA(anything),
    );
    expect(stores, hasLength(1));
    await expectLater(
      storage.plan(expected: before, targetStore: _native),
      throwsA(anything),
    );
    expect(stores, hasLength(1));
    expect(stores.single.closeCalls, 2);
    failVerifierClose = false;
    await storage.plan(expected: before, targetStore: _native);
    expect(stores, hasLength(2));
    expect(stores.first.closeCalls, 3);
    expect(stores.last.closeCalls, 1);
  });

  test('partial migration retains exact maintenance lease and fences native rearm until recovery', () async {
    final planned = await storage.plan(
      expected: await storage.snapshot(),
      targetStore: _native,
    );
    final maintenance = OwnerMaintenanceClient(rpc: rpc);
    final lease = await maintenance.acquire(nonce: 'storage-plan');
    final held = await storage.snapshot();
    expect(held.health, AndroidOfflineStorageHealth.recoveryRequired);
    expect(held.recoveryRequired, isFalse);
    storeAvailable = false;
    await expectLater(
      storage.apply(expected: held, planId: planned.pending!.id, lease: lease),
      throwsA(anything),
    );
    final partial = await storage.snapshot();
    expect(partial.recoveryRequired, isTrue);
    expect(
      (await owner.database.getBackupRestoreMaintenance()).activeLease,
      lease,
    );
    nativeCalls.clear();
    await expectLater(
      maintenance.release(lease),
      throwsA(isA<OwnerUnavailableException>()),
    );
    expect(
      (await owner.database.getBackupRestoreMaintenance()).activeLease,
      lease,
    );
    expect(await owner.refreshBackupRecovery(), isFalse);
    await owner.startSystemHost(hostId: 'stale-storage', mode: 'repair');
    expect(
      nativeCalls.where((call) => call.method == 'rearmSchedule'),
      isEmpty,
    );
    expect(owner.downloads.executionPermitted, isFalse);
    storeAvailable = true;
    final renewed = OfflineNativeStore(
      treeUri: _native.treeUri,
      rootUri: _native.rootUri,
      markerUri: _native.markerUri,
      storeId: _native.storeId,
      grantPersistedAtMillis: 200,
    );
    final repaired = await storage.reauthorize(
      expected: await storage.snapshot(),
      planId: planned.pending!.id,
      lease: lease,
      renewedStores: [renewed],
    );
    expect(repaired.pending!.toJson(), planned.pending!.toJson());
    expect(owner.storage.effectiveNativeStore(_native), renewed);
    expect(repaired.recoveryRequired, isTrue);
    final completed = await storage.apply(
      expected: await storage.snapshot(refresh: true),
      planId: planned.pending!.id,
      lease: lease,
    );
    expect(completed.pending, isNull);
    expect(completed.active!.nativeStore, _native);
    expect(owner.storage.effectiveNativeStore(_native), renewed);
    expect(completed.recoveryRequired, isFalse);
    expect(owner.downloads.mediaMigrationBlocked, isFalse);
    final released = await maintenance.release(lease);
    expect(released.recoveryRequired, isFalse);
    expect(owner.downloads.executionPermitted, isFalse);
  });

  test(
    'cold Owner completes a persisted started plan before ordinary admission',
    () async {
      final coldDirectory = await Directory.systemTemp.createTemp(
        'cold-storage-recovery-',
      );
      final control = await Directory('${coldDirectory.path}/offline_control')
          .create();
      final target = OfflineMediaStoreDescriptor(
        kind: OfflineMediaStoreKind.androidSaf,
        storeId: _native.storeId,
        storageGeneration: 2,
        nativeStore: _native,
      );
      final plan = AndroidOfflineStoragePlan(
        id: '22222222222222222222222222222222',
        source: null,
        target: target,
        targetGeneration: 2,
      );
      await File('${control.path}/android-offline-storage.json').writeAsString(
        jsonEncode({
          'version': 1,
          'revision': 3,
          'generation': 1,
          'active': null,
          'pending': plan.toJson(),
          'applied': false,
          'migrationStarted': true,
          'retained': [],
          'grantOverrides': [],
        }),
        flush: true,
      );
      final coldTokens = _Tokens();
      final cold = await AndroidOwnerRuntime.open(
        bootId: 'cold-owner',
        directory: coldDirectory,
        tokenStore: coldTokens,
        createMediaStore: (descriptor) async => _Store(descriptor, () => true),
      );
      try {
        expect(cold.requiresBackupRecovery, isFalse);
        expect(cold.storage.snapshot.pending, isNull);
        expect(cold.storage.snapshot.active, target);
        expect(cold.mediaStores.activeDescriptor, target);
        expect(cold.downloads.executionPermitted, isFalse);
        expect(coldTokens.restoring.isCompleted, isFalse);
      } finally {
        coldTokens.resume.complete();
        await cold.close();
        await coldDirectory.delete(recursive: true);
      }
    },
  );

  test('exact shutdown retirement releases capability but permanently freezes this Owner', () async {
    final planned = await storage.plan(
      expected: await storage.snapshot(),
      targetStore: _native,
    );
    final maintenance = OwnerMaintenanceClient(rpc: rpc);
    final lease = await maintenance.acquire(nonce: 'failed-storage-shutdown');
    storeAvailable = false;
    await expectLater(
      storage.apply(
        expected: await storage.snapshot(),
        planId: planned.pending!.id,
        lease: lease,
      ),
      throwsA(anything),
    );
    nativeCalls.clear();
    final retired = await maintenance.retire(lease);
    expect(retired.recoveryRequired, isTrue);
    expect(retired.persistentBlocked, isFalse);
    expect(
      (await owner.database.getBackupRestoreMaintenance()).activeLease,
      isNull,
    );
    expect(owner.storage.recoveryRequired, isTrue);
    expect(
      nativeCalls.where((value) => value.method == 'rearmSchedule'),
      isEmpty,
    );
    expect(
      nativeCalls
          .where((value) => value.method == 'setMaintenanceGate')
          .every((value) => (value.arguments as Map)['blocked'] == true),
      isTrue,
    );
    expect((await maintenance.retire(lease)).recoveryRequired, isTrue);
    await expectLater(
      maintenance.refresh(),
      throwsA(isA<OwnerUnavailableException>()),
    );
    await expectLater(
      maintenance.acquire(nonce: 'replacement'),
      throwsA(isA<OwnerUnavailableException>()),
    );
    await expectLater(
      storage.snapshot(refresh: true),
      throwsA(isA<OwnerUnavailableException>()),
    );
    final other = BackupRestoreMaintenanceLease.fromJson({
      ...lease.toJson(),
      'nonce': 'other',
    });
    await expectLater(
      maintenance.retire(other),
      throwsA(isA<OwnerUnavailableException>()),
    );
  });

  test('shutdown can retire the last exactly released lease after later activation failed', () async {
    tokens.resume.complete();
    final maintenance = OwnerMaintenanceClient(rpc: rpc);
    final lease = await maintenance.acquire(nonce: 'activated-then-failed');
    expect((await maintenance.release(lease)).recoveryRequired, isFalse);
    expect(
      (await owner.database.getBackupRestoreMaintenance()).activeLease,
      isNull,
    );
    nativeCalls.clear();
    final retired = await maintenance.retire(lease);
    expect(retired.recoveryRequired, isTrue);
    expect(retired.persistentBlocked, isFalse);
    expect(owner.downloads.executionPermitted, isFalse);
    expect(
      nativeCalls.where((call) => call.method == 'rearmSchedule'),
      isEmpty,
    );
    expect((await maintenance.retire(lease)).recoveryRequired, isTrue);
    await expectLater(
      maintenance.refresh(),
      throwsA(isA<OwnerUnavailableException>()),
    );
  });
}
