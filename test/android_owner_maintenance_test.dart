import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
// Test confirmed preference failure through the production restore service.
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:tuneberth/core/auth/auth_tokens.dart';
import 'package:tuneberth/core/auth/cloud115_account.dart';
import 'package:tuneberth/core/auth/cloud115_user.dart';
import 'package:tuneberth/core/auth/token_store.dart';
import 'package:tuneberth/core/backup/backup_archive.dart';
import 'package:tuneberth/core/backup/backup_restore_service.dart';
import 'package:tuneberth/core/network/open115_client.dart';
import 'package:tuneberth/core/network/open115_models.dart';
import 'package:tuneberth/core/network/open115_exception.dart';
import 'package:tuneberth/core/owner/android_owner_runtime.dart';
import 'package:tuneberth/core/owner/owner_client.dart';
import 'package:tuneberth/core/owner/owner_downloads.dart';
import 'package:tuneberth/core/owner/owner_maintenance.dart';
import 'package:tuneberth/core/owner/owner_rpc.dart';
import 'package:tuneberth/core/owner/owner_wire.dart';
import 'package:tuneberth/core/storage/app_preferences.dart';
import 'package:tuneberth/core/storage/music_database.dart';
import 'package:tuneberth/core/storage/music_database_snapshot.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/offline/domain/offline_owner_protocol.dart';
import 'package:tuneberth/features/offline/domain/offline_schedule_outbox.dart';
import 'package:tuneberth/features/offline/data/offline_download_manager.dart';
import 'package:tuneberth/features/offline/data/offline_owner_downloads.dart';
import 'package:tuneberth/features/offline/domain/offline_downloads.dart';
import 'package:tuneberth/features/playback/domain/playback_source.dart';

final class _Preferences extends InMemorySharedPreferencesStore {
  _Preferences() : super.empty();
  bool failMuted = false;
  @override
  Future<bool> setValue(String valueType, String key, Object value) {
    if (failMuted && key.endsWith('tuneberth.playback.muted')) {
      return Future.value(false);
    }
    return super.setValue(valueType, key, value);
  }
}

final class _Tokens implements AuthorizationTokenStore {
  AuthTokens? tokens = const AuthTokens(
    accessToken: 'maintenance-fixture-access',
    refreshToken: 'maintenance-fixture-refresh',
  );
  int reads = 0;
  @override
  int? authorizationGeneration = 11;
  @override
  Future<AuthTokens?> read() async {
    reads++;
    return tokens;
  }

  @override
  Future<void> write(AuthTokens value) async => tokens = value;
  @override
  Future<void> clear() async {
    tokens = null;
    authorizationGeneration = authorizationGeneration! + 1;
  }

  @override
  Future<void> beginReplacement() => clear();
  @override
  Future<void> observeForReplacement() async {}
}

final class _Api extends Open115Client {
  _Api()
    : super(
        httpClient: MockClient(
          (_) async => throw StateError('Unexpected HTTP'),
        ),
        minRequestInterval: Duration.zero,
      );
  Completer<void>? profileGate;
  Completer<void>? profileReached;
  bool profileFails = false;
  int sourceRequests = 0;
  @override
  Future<Cloud115User> getUserInfo(String accessToken) async {
    if (!(profileReached?.isCompleted ?? true)) profileReached!.complete();
    await profileGate?.future;
    if (profileFails) {
      throw const Open115Exception(
        kind: Open115ErrorKind.network,
        message: 'Profile offline',
      );
    }
    return const Cloud115User(userId: 'owner-account', userName: 'Owner');
  }

  @override
  Future<Open115DownloadInfo> getDownloadUrl({
    required String accessToken,
    required String pickCode,
    String? expectedFileId,
    String? ua,
  }) async {
    sourceRequests++;
    throw StateError('A withdrawn host must not resolve download sources');
  }
}

final class _ManifestFailure extends IOOverrides {
  int remaining = 1;
  int attempts = 0;
  @override
  File createFile(String path) {
    final file = super.createFile(path);
    return path.endsWith('manifest.json.tmp') ? _Manifest(file, this) : file;
  }
}

final class _Manifest implements File {
  _Manifest(this.file, this.failure);
  final File file;
  final _ManifestFailure failure;
  @override
  String get path => file.path;
  @override
  Future<File> writeAsString(
    String contents, {
    FileMode mode = FileMode.write,
    Encoding encoding = utf8,
    bool flush = false,
  }) async {
    failure.attempts++;
    if (failure.remaining > 0) {
      failure.remaining--;
      throw const FileSystemException(
        'Injected one-shot suspend checkpoint failure',
      );
    }
    return file.writeAsString(
      contents,
      mode: mode,
      encoding: encoding,
      flush: flush,
    );
  }

  @override
  Future<File> rename(String path) => file.rename(path);
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _Transport implements OwnerTransport {
  _Transport(this.owner, this.connectionId, this.directory);
  final AndroidOwnerRuntime owner;
  final String connectionId;
  final Directory directory;
  bool detached = false;
  @override
  Stream<String> get events => const Stream.empty();
  @override
  Stream<void> get disconnects => const Stream.empty();
  @override
  Future<OwnerHandshake> attach() async {
    if (detached) throw const OwnerUnavailableException();
    return OwnerHandshake(
      bootId: owner.bootId,
      connectionId: connectionId,
      filesPath: directory.path,
      cachePath: directory.path,
    );
  }

  @override
  Future<String> exchange(String frame) {
    if (detached) return Future.error(const OwnerUnavailableException());
    return owner.server.exchange(connectionId, frame);
  }

  @override
  Future<void> detach() async {
    if (detached) return;
    detached = true;
    await owner.detachConnection(connectionId);
  }
}

Future<void> _until(bool Function() predicate) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (!predicate()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('Owner maintenance did not settle');
    }
    await Future<void>.delayed(const Duration(milliseconds: 2));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('tuneberth/owner_runtime');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late Directory directory;
  late MusicDatabase external;
  late AppPreferences preferences;
  late _Preferences preferenceStore;
  late _Api api;
  late AndroidOwnerRuntime owner;
  late OwnerClient host;
  late OwnerClient observer;
  final connections = <OwnerClient>[];
  final calls = <MethodCall>[];
  Completer<void>? activeGate;
  Completer<void>? activeReached;
  Completer<void>? closedGateAck;
  Completer<void>? closedGateReached;
  Completer<void>? openGateAck;
  Completer<void>? openGateReached;
  Future<void> Function()? onNativeOpen;
  var rearmFailures = 0;
  var closeGateFailures = 0;
  var lostOpenAcks = 0;
  var finishHostBlocked = false;
  var nativeBlocked = false;
  var nativeGeneration = 0;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    preferenceStore = _Preferences();
    SharedPreferencesStorePlatform.instance = preferenceStore;
    preferences = await AppPreferences.load();
    directory = await Directory.systemTemp.createTemp(
      'tuneberth-owner-maintenance-',
    );
    calls.clear();
    connections.clear();
    activeGate = null;
    activeReached = null;
    closedGateAck = null;
    closedGateReached = null;
    openGateAck = null;
    openGateReached = null;
    onNativeOpen = null;
    rearmFailures = 0;
    closeGateFailures = 0;
    lostOpenAcks = 0;
    finishHostBlocked = false;
    nativeBlocked = false;
    nativeGeneration = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      if (call.method == 'active' && call.arguments == true) {
        if (!(activeReached?.isCompleted ?? true)) activeReached!.complete();
        await activeGate?.future;
      }
      if (call.method == 'setMaintenanceGate') {
        final arguments = OwnerWire.object(call.arguments);
        expect(arguments.keys.toSet(), {'generation', 'blocked'});
        final generation = arguments['generation'] as int;
        expect(generation, greaterThan(nativeGeneration));
        nativeGeneration = generation;
        nativeBlocked = arguments['blocked'] as bool;
        if (nativeBlocked) {
          if (!(closedGateReached?.isCompleted ?? true)) {
            closedGateReached!.complete();
          }
          await closedGateAck?.future;
          if (closeGateFailures > 0) {
            closeGateFailures--;
            throw PlatformException(code: 'injected_closed_gate_ack_failure');
          }
        } else {
          if (!(openGateReached?.isCompleted ?? true)) {
            openGateReached!.complete();
          }
          final opening = onNativeOpen;
          onNativeOpen = null;
          await opening?.call();
          await openGateAck?.future;
          if (lostOpenAcks > 0) {
            lostOpenAcks--;
            throw PlatformException(code: 'injected_lost_open_ack');
          }
        }
      }
      if (call.method == 'rearmSchedule') {
        final arguments = OwnerWire.object(call.arguments);
        expect(arguments.keys.toSet(), {'snapshot'});
        OfflineScheduleSnapshot.fromJson(
          jsonDecode(arguments['snapshot'] as String),
        );
        if (rearmFailures > 0) {
          rearmFailures--;
          throw PlatformException(code: 'injected_rearm_failure');
        }
      }
      if (call.method == 'finishHost' && finishHostBlocked) {
        throw PlatformException(code: 'injected_host_finish_failure');
      }
      return null;
    });
    api = _Api();
    owner = await AndroidOwnerRuntime.open(
      bootId: 'maintenance-runtime',
      directory: directory,
      preferences: preferences,
      tokenStore: _Tokens(),
      client: api,
    );
    external = await MusicDatabase.open(
      customPath: p.join(directory.path, 'tuneberth_library.db'),
    );
    await owner.account.restore();
    await _until(
      () =>
          calls.isNotEmpty &&
          calls.last.method == 'active' &&
          calls.last.arguments == false,
    );
    host = OwnerClient(transport: _Transport(owner, 'host-a', directory));
    observer = OwnerClient(
      transport: _Transport(owner, 'observer-b', directory),
    );
    connections.addAll([host, observer]);
    await host.initialize();
    await observer.initialize();
  });

  tearDown(() async {
    if (api.profileGate != null && !api.profileGate!.isCompleted) {
      api.profileGate!.complete();
    }
    finishHostBlocked = false;
    if (activeGate != null && !activeGate!.isCompleted) activeGate!.complete();
    if (closedGateAck != null && !closedGateAck!.isCompleted) {
      closedGateAck!.complete();
    }
    if (openGateAck != null && !openGateAck!.isCompleted) {
      openGateAck!.complete();
    }
    for (final connection in connections.reversed) {
      await connection.close();
    }
    await owner.close();
    await external.close();
    await directory.delete(recursive: true);
    messenger.setMockMethodCallHandler(channel, null);
  });

  OwnerMaintenanceClient maintenance(OwnerClient rpc) =>
      OwnerMaintenanceClient(rpc: rpc);

  Future<void> expectOrdinaryBlocked(OwnerClient rpc) async {
    for (final (operation, payload) in <(String, Map<String, Object?>)>[
      ('downloads.page', {'snapshotId': null, 'offset': 0}),
      ('account.restore', {}),
      ('gateway.getTrack', {'trackId': '115:fixture'}),
    ]) {
      await expectLater(
        rpc.call(operation, payload),
        throwsA(isA<OwnerUnavailableException>()),
      );
    }
  }

  Future<BackupArchive> archive() async => BackupArchive(
    sourceLibraryId: '0123456789abcdef0123456789abcdef',
    createdAtMillis: 100,
    database: MusicDatabaseBackupSnapshot(
      catalogRevision: 0,
      localRevision: 0,
      tracks: const [
        BackupTrackRecord(
          track: MusicTrack(
            id: 'local:old',
            sourceId: '/old-device/song.flac',
            sourceType: MusicSourceType.local,
            title: '恢复后等待重新关联',
          ),
          updatedAtMillis: 1,
        ),
      ],
      favorites: const [],
      playlists: const [],
      playlistItems: const [],
      history: const [
        BackupHistoryRecord(
          trackId: 'local:old',
          lastPositionMs: 120,
          playCount: 7,
          lastPlayedAtMillis: 20,
        ),
      ],
      localRoots: const [],
      reservedIdentityIds: const {},
    ),
    preferences: await preferences.exportSnapshot(),
  );

  test('acquire gates synchronously and drains a download admitted before native ACK', () async {
    final downloads = NativeOfflineOwnerConnection(observer);
    addTearDown(downloads.detach);
    final page = await downloads.readPage();
    await downloads.releaseSnapshot(page.snapshotId);
    activeGate = Completer<void>();
    activeReached = Completer<void>();
    final oldRequest = downloads
        .execute(
          OfflineOwnerCommand(
            commandId: 'old-quota:1',
            identity: page.identity,
            operation: OfflineOwnerOperation.setQuota,
            storageQuotaBytes: 64 * 1024 * 1024,
          ),
        )
        .then<Object>((receipt) => receipt, onError: (Object error) => error);
    await activeReached!.future.timeout(const Duration(seconds: 5));
    var acquired = false;
    final acquisition = maintenance(host)
        .acquire(nonce: 'drain-old-command')
        .then((lease) {
          acquired = true;
          return lease;
        });
    await _until(() => owner.requiresBackupRecovery);
    final duplicate = maintenance(host).acquire(nonce: 'drain-old-command');
    expect(acquired, isFalse);
    await expectOrdinaryBlocked(observer);
    expect(owner.downloads.executionPermitted, isFalse);
    activeGate!.complete();
    final outcome = await oldRequest.timeout(const Duration(seconds: 5));
    if (outcome is OfflineOwnerReceipt) {
      expect(outcome.commandId, 'old-quota:1');
    } else {
      // Suspension can advance the endpoint revision during the receipt's
      // catalog read. The existing protocol then conservatively withholds its
      // mutation ACK. Drain must still await the actual write, without replay.
      expect(outcome, isA<OwnerUnavailableException>());
    }
    final lease = await acquisition.timeout(const Duration(seconds: 5));
    expect(owner.downloads.storageQuotaBytes, 64 * 1024 * 1024);
    expect(preferences.offlineStorageQuotaBytes, 64 * 1024 * 1024);
    expect(await duplicate.timeout(const Duration(seconds: 5)), lease);
    expect(nativeBlocked, isTrue);
    expect((await external.getBackupRestoreMaintenance()).activeLease, lease);
    await observer.call('account.cancelAuthorizing', {});
    await observer.call('account.disconnect', {});
    expect(owner.account.isConnected, isFalse);
    await expectOrdinaryBlocked(observer);
    await maintenance(host).release(lease);
    expect(owner.downloads.executionPermitted, isFalse);
  });

  test('exact acquisition is shared while other connections and stale releases are rejected', () async {
    final client = maintenance(host);
    final first = await client.acquire(nonce: 'held-attempt');
    final duplicate = await client.acquire(nonce: 'held-attempt');
    expect(duplicate, first);
    await expectLater(
      maintenance(observer).acquire(nonce: 'other-connection'),
      throwsA(isA<OwnerUnavailableException>()),
    );
    await expectLater(
      maintenance(observer).release(first),
      throwsA(isA<OwnerUnavailableException>()),
    );
    final stale = BackupRestoreMaintenanceLease(
      bootId: first.bootId,
      connectionId: first.connectionId,
      generation: first.generation + 1,
      token: first.token,
      nonce: first.nonce,
    );
    await expectLater(
      client.release(stale),
      throwsA(isA<OwnerUnavailableException>()),
    );
    expect((await external.getBackupRestoreMaintenance()).activeLease, first);
    await expectLater(external.createPlaylist('应受预留阻止'), throwsA(anything));
    calls.clear();
    final status = await client.release(first);
    expect(status.recoveryRequired, isFalse);
    expect(status.persistentBlocked, isFalse);
    final rearmIndex = calls.indexWhere(
      (call) => call.method == 'rearmSchedule',
    );
    final openIndex = calls.indexWhere(
      (call) =>
          call.method == 'setMaintenanceGate' &&
          (call.arguments as Map)['blocked'] == false,
    );
    expect(rearmIndex, greaterThanOrEqualTo(0));
    expect(openIndex, greaterThan(rearmIndex));
    expect(nativeBlocked, isFalse);
    expect(owner.downloads.executionPermitted, isFalse);
    expect(
      await observer.call('downloads.page', {'snapshotId': null, 'offset': 0}),
      isNotEmpty,
    );
    await external.createPlaylist('显式释放后可写');
  });

  test('pending preference failure survives release, detach and another host recovery', () async {
    final first = await maintenance(host).acquire(nonce: 'partial-preferences');
    final restore = BackupRestoreService(
      database: external,
      preferences: preferences,
      maintenanceLease: first,
    );
    final preview = await restore.preview(await archive());
    preferenceStore.failMuted = true;
    await expectLater(
      restore.apply(preview),
      throwsA(isA<BackupRestoreException>()),
    );
    preferenceStore.failMuted = false;
    final before = await external.getBackupSnapshot();
    expect(before.tracks.single.track.needsRelink, isTrue);
    expect(before.history.single.playCount, 7);
    final status = await maintenance(host).release(first);
    expect(status.recoveryRequired, isTrue);
    expect(status.persistentBlocked, isTrue);
    expect((await external.getBackupRestoreMaintenance()).activeLease, isNull);
    expect(nativeBlocked, isTrue);
    await host.close();
    final second = await maintenance(observer)
        .acquire(nonce: 'recover-committed-target');
    expect(second.generation, greaterThan(first.generation));
    final resumed = BackupRestoreService(
      database: external,
      preferences: preferences,
      maintenanceLease: second,
    );
    final receipt = await resumed.recoverPending();
    expect(receipt!.preferencesPending, isFalse);
    final after = await external.getBackupSnapshot();
    expect(after.catalogRevision, before.catalogRevision);
    expect(after.tracks, hasLength(1));
    expect(after.history.single.playCount, 7);
    await expectLater(external.createPlaylist('重建仍未完成'), throwsA(anything));
    final reopened = await maintenance(observer).release(second);
    expect(reopened.recoveryRequired, isFalse);
    expect(reopened.persistentBlocked, isFalse);
    expect(
      (await external.getBackupSnapshot()).tracks.single.track.needsRelink,
      isTrue,
    );
    expect(owner.downloads.executionPermitted, isFalse);
  });

  test(
    'detach revokes the exact held lease before a delayed restore can merge',
    () async {
      final held = await maintenance(host).acquire(nonce: 'detached-preview');
      final restore = BackupRestoreService(
        database: external,
        preferences: preferences,
        maintenanceLease: held,
      );
      final preview = await restore.preview(await archive());
      await host.close();
      final state = await external.getBackupRestoreMaintenance();
      expect(state.activeLease, isNull);
      expect(state.pendingDigest, isNull);
      expect(nativeBlocked, isFalse);
      final newer = await maintenance(observer).acquire(nonce: 'new-host');
      await expectLater(
        restore.apply(preview),
        throwsA(isA<BackupRestoreException>()),
      );
      expect((await external.getBackupSnapshot()).tracks, isEmpty);
      expect(
        await external.getBackupRestoreReceipt(preview.archiveDigest),
        isNull,
      );
      expect((await external.getBackupRestoreMaintenance()).activeLease, newer);
      await maintenance(observer).release(newer);
    },
  );

  test(
    'detach after merge preserves pending and permits exact target recovery',
    () async {
      final held = await maintenance(host).acquire(nonce: 'detach-after-merge');
      final restore = BackupRestoreService(
        database: external,
        preferences: preferences,
        maintenanceLease: held,
      );
      preferenceStore.failMuted = true;
      await expectLater(
        restore.apply(await restore.preview(await archive())),
        throwsA(isA<BackupRestoreException>()),
      );
      preferenceStore.failMuted = false;
      final before = await external.getBackupSnapshot();
      await host.close();
      final detached = await external.getBackupRestoreMaintenance();
      expect(detached.activeLease, isNull);
      expect(detached.pendingDigest, isNotNull);
      expect(nativeBlocked, isTrue);
      await expectOrdinaryBlocked(observer);
      final next = await maintenance(observer)
          .acquire(nonce: 'after-detach-recovery');
      await BackupRestoreService(
        database: external,
        preferences: preferences,
        maintenanceLease: next,
      ).recoverPending();
      expect(
        (await external.getBackupSnapshot()).catalogRevision,
        before.catalogRevision,
      );
      await maintenance(observer).release(next);
      expect(owner.requiresBackupRecovery, isFalse);
    },
  );

  test(
    'failed native rearm retains the gate and retries exact release safely',
    () async {
      final client = maintenance(host);
      final lease = await client.acquire(nonce: 'rearm-retry');
      rearmFailures = 1;
      await expectLater(
        client.release(lease),
        throwsA(isA<OwnerUnavailableException>()),
      );
      expect(owner.requiresBackupRecovery, isTrue);
      expect(nativeBlocked, isTrue);
      expect(
        (await external.getBackupRestoreMaintenance()).activeLease,
        isNull,
      );
      await expectOrdinaryBlocked(observer);
      final current = await owner.downloads.readCurrentSchedule();
      calls.clear();
      final status = await client.release(lease);
      expect(status.recoveryRequired, isFalse);
      expect(status.persistentBlocked, isFalse);
      final rearm = calls.firstWhere((call) => call.method == 'rearmSchedule');
      final snapshot = OfflineScheduleSnapshot.fromJson(
        jsonDecode((rearm.arguments as Map)['snapshot'] as String),
      );
      expect(snapshot.revision, current.revision);
      expect(snapshot.hasSameTargets(current), isTrue);
      expect(nativeBlocked, isFalse);
      expect(owner.downloads.executionPermitted, isFalse);
      final firstPage = await observer.call('downloads.page', {
        'snapshotId': null,
        'offset': 0,
      });
      expect(firstPage, isNotEmpty);
      await observer.call('downloads.release', {
        'snapshotId': firstPage['snapshotId'],
      });
    },
  );

  test(
    'failed acquire gate ACK stays closed and same nonce can retry',
    () async {
      closeGateFailures = 1;
      final control = maintenance(host);
      await expectLater(
        control.acquire(nonce: 'gate-ack-retry'),
        throwsA(isA<OwnerUnavailableException>()),
      );
      expect(nativeBlocked, isTrue);
      expect(owner.requiresBackupRecovery, isTrue);
      expect(
        (await external.getBackupRestoreMaintenance()).activeLease,
        isNull,
      );
      await expectOrdinaryBlocked(observer);
      await expectLater(
        maintenance(observer).acquire(nonce: 'cannot-overtake-failed-attempt'),
        throwsA(isA<OwnerUnavailableException>()),
      );
      final lease = await control.acquire(nonce: 'gate-ack-retry');
      expect(lease.generation, 1);
      expect((await external.getBackupRestoreMaintenance()).activeLease, lease);
      expect(
        calls.where(
          (call) =>
              call.method == 'setMaintenanceGate' &&
              (call.arguments as Map)['blocked'] == true,
        ),
        hasLength(greaterThanOrEqualTo(2)),
      );
      await control.release(lease);
      expect(nativeBlocked, isFalse);
    },
  );

  test('lost native open ACK is withdrawn with a newer gate before exact release retry', () async {
    final control = maintenance(host);
    final lease = await control.acquire(nonce: 'lost-open-ack');
    calls.clear();
    lostOpenAcks = 1;
    await expectLater(
      control.release(lease),
      throwsA(isA<OwnerUnavailableException>()),
    );
    expect(owner.requiresBackupRecovery, isTrue);
    expect(nativeBlocked, isTrue);
    expect(owner.downloads.executionPermitted, isFalse);
    final gates = calls
        .where((call) => call.method == 'setMaintenanceGate')
        .map((call) => OwnerWire.object(call.arguments))
        .toList();
    final opened = gates.indexWhere((gate) => gate['blocked'] == false);
    expect(opened, greaterThanOrEqualTo(0));
    expect(gates[opened + 1]['blocked'], isTrue);
    expect(
      gates[opened + 1]['generation'] as int,
      greaterThan(gates[opened]['generation'] as int),
    );
    await expectOrdinaryBlocked(observer);
    final status = await control.release(lease);
    expect(status.recoveryRequired, isFalse);
    expect(status.persistentBlocked, isFalse);
    expect(nativeBlocked, isFalse);
    expect(owner.downloads.executionPermitted, isFalse);
    expect(
      await observer.call('downloads.page', {'snapshotId': null, 'offset': 0}),
      isNotEmpty,
    );
  });

  test(
    'system host arriving during acquire gate ACK ends without execution',
    () async {
      closedGateAck = Completer<void>();
      closedGateReached = Completer<void>();
      final acquisition = maintenance(host)
          .acquire(nonce: 'host-during-gate-ack');
      await closedGateReached!.future.timeout(const Duration(seconds: 5));
      final nativeHost = owner.startSystemHost(
        hostId: 'arrived-while-maintaining',
        mode: 'network',
        snapshot: OfflineScheduleSnapshot(
          revision: 1,
          targets: [
            OfflineScheduleTarget(
              entryId: 'stale-system-target',
              intentRevision: 1,
              queueOrdinal: 1,
              accountId: 'owner-account',
              authorizationGeneration: 11,
            ),
          ],
        ),
      );
      expect(owner.downloads.executionPermitted, isFalse);
      await nativeHost.timeout(const Duration(seconds: 5));
      expect(
        calls.any(
          (call) =>
              call.method == 'finishHost' &&
              call.arguments == 'arrived-while-maintaining',
        ),
        isTrue,
      );
      expect(calls.where((call) => call.method == 'failed'), isEmpty);
      expect(
        (await external.getBackupRestoreMaintenance()).activeLease,
        isNull,
      );
      closedGateAck!.complete();
      final lease = await acquisition.timeout(const Duration(seconds: 5));
      expect(owner.downloads.executionPermitted, isFalse);
      await maintenance(host).release(lease);
    },
  );

  test(
    'close racing a cold release cannot initialize after its held gate ACK',
    () async {
      for (final connection in connections.reversed) {
        await connection.close();
      }
      connections.clear();
      await owner.close();
      await external.close();
      final coldDirectory = Directory(p.join(directory.path, 'cold-owner'));
      await coldDirectory.create();
      external = await MusicDatabase.open(
        customPath: p.join(coldDirectory.path, 'tuneberth_library.db'),
      );
      final prior = await external.acquireBackupRestoreMaintenance(
        bootId: 'prior-process',
        connectionId: 'prior-host',
        nonce: 'prior-reservation',
      );
      nativeGeneration = 0;
      nativeBlocked = true;
      final coldTokens = _Tokens();
      owner = await AndroidOwnerRuntime.open(
        bootId: 'cold-maintenance-runtime',
        directory: coldDirectory,
        preferences: preferences,
        tokenStore: coldTokens,
        client: _Api(),
      );
      host = OwnerClient(
        transport: _Transport(owner, 'cold-host', coldDirectory),
      );
      connections.add(host);
      await host.initialize();
      await external.releaseBackupRestoreMaintenance(prior);
      final control = maintenance(host);
      final held = await control.acquire(nonce: 'cold-owned-reservation');
      expect(
        await Directory(p.join(coldDirectory.path, 'offline_audio')).exists(),
        isFalse,
      );
      closedGateAck = Completer<void>();
      closedGateReached = Completer<void>();
      final releasing = control.release(held);
      final rejected = expectLater(
        releasing,
        throwsA(isA<OwnerUnavailableException>()),
      );
      await closedGateReached!.future.timeout(const Duration(seconds: 5));
      var closed = false;
      final closing = owner.close().then((_) => closed = true);
      await Future<void>.delayed(Duration.zero);
      expect(closed, isFalse);
      expect(coldTokens.reads, 0);
      expect(
        await Directory(p.join(coldDirectory.path, 'offline_audio')).exists(),
        isFalse,
      );
      closedGateAck!.complete();
      await rejected;
      await closing;
      expect(coldTokens.reads, 0);
      expect(
        await Directory(p.join(coldDirectory.path, 'offline_audio')).exists(),
        isFalse,
      );
      expect(owner.downloads.executionPermitted, isFalse);
      expect(
        (await external.getBackupRestoreMaintenance()).activeLease,
        isNull,
      );
      await expectLater(owner.database.getCatalogRevision(), throwsA(anything));
    },
  );

  test('acquire must reconfirm the exact native host finish after repeated ACK failures', () async {
    const hostId = 'host-awaiting-confirmed-native-finish';
    await owner.downloads.enqueue(
      const MusicTrack(
        id: '115:drain-host',
        sourceId: 'drain-host',
        sourceType: MusicSourceType.cloud115,
        title: 'Host drain fixture',
        extension: 'flac',
        pickCode: 'drain-host',
        fileSize: 131072,
      ),
    );
    final snapshot = await owner.downloads.readCurrentSchedule();
    expect(snapshot.targets, hasLength(1));
    api.profileGate = Completer<void>();
    api.profileReached = Completer<void>();
    final starting = owner.startSystemHost(
      hostId: hostId,
      mode: 'network',
      snapshot: snapshot,
    );
    await api.profileReached!.future.timeout(const Duration(seconds: 5));
    finishHostBlocked = true;
    final control = maintenance(host);
    final acquiring = control.acquire(nonce: 'host-finish-recovery');
    final firstRejected = expectLater(
      acquiring,
      throwsA(isA<OwnerUnavailableException>()),
    );
    await _until(() => owner.requiresBackupRecovery);
    api.profileGate!.complete();
    await starting.timeout(const Duration(seconds: 5));
    await firstRejected.timeout(const Duration(seconds: 5));
    expect((await external.getBackupRestoreMaintenance()).activeLease, isNull);
    expect(nativeBlocked, isTrue);
    expect(api.sourceRequests, 0);
    final firstFinishes = calls
        .where(
          (call) => call.method == 'finishHost' && call.arguments == hostId,
        )
        .length;
    expect(firstFinishes, greaterThan(0));
    await expectLater(
      control.acquire(nonce: 'host-finish-recovery'),
      throwsA(isA<OwnerUnavailableException>()),
    );
    final secondFinishes = calls
        .where(
          (call) => call.method == 'finishHost' && call.arguments == hostId,
        )
        .length;
    expect(secondFinishes, greaterThan(firstFinishes));
    expect((await external.getBackupRestoreMaintenance()).activeLease, isNull);
    await expectOrdinaryBlocked(observer);
    finishHostBlocked = false;
    final lease = await control
        .acquire(nonce: 'host-finish-recovery')
        .timeout(const Duration(seconds: 5));
    final finalFinishes = calls
        .where(
          (call) => call.method == 'finishHost' && call.arguments == hostId,
        )
        .length;
    expect(finalFinishes, greaterThan(secondFinishes));
    expect((await external.getBackupRestoreMaintenance()).activeLease, lease);
    expect(
      calls
          .where((call) => call.method == 'finishHost')
          .every((call) => call.arguments == hostId),
      isTrue,
    );
    expect(api.sourceRequests, 0);
    expect(owner.downloads.executionPermitted, isFalse);
    await control.release(lease);
  });

  test('same nonce can retry a one-shot suspension manifest failure without reopening admission', () async {
    final failure = _ManifestFailure();
    final revision = await external.getCatalogRevision();
    final control = maintenance(host);
    await IOOverrides.runWithIOOverrides(() async {
      await expectLater(
        control.acquire(nonce: 'checkpoint-retry'),
        throwsA(isA<OwnerUnavailableException>()),
      );
      expect(failure.remaining, 0);
      expect(failure.attempts, greaterThan(0));
      expect(owner.requiresBackupRecovery, isTrue);
      expect(nativeBlocked, isTrue);
      expect(
        (await external.getBackupRestoreMaintenance()).activeLease,
        isNull,
      );
      expect(await external.getCatalogRevision(), revision);
      await expectOrdinaryBlocked(observer);
      final beforeRetry = failure.attempts;
      final lease = await control.acquire(nonce: 'checkpoint-retry');
      expect(failure.attempts, greaterThan(beforeRetry));
      expect((await external.getBackupRestoreMaintenance()).activeLease, lease);
      expect(lease.generation, 1);
      expect(owner.downloads.executionPermitted, isFalse);
      await control.release(lease);
      expect(owner.requiresBackupRecovery, isFalse);
    }, failure);
  });

  test(
    'cold refresh keeps ordinary RPC closed until native open acknowledgement',
    () async {
      for (final connection in connections.reversed) {
        await connection.close();
      }
      connections.clear();
      await owner.close();
      await external.close();
      final coldDirectory = Directory(p.join(directory.path, 'cold-open-ack'));
      await coldDirectory.create();
      final body = List<int>.generate(1024, (index) => index % 251);
      final coldTrack = MusicTrack(
        id: '115:cold-copy',
        sourceId: 'cold-copy',
        sourceType: MusicSourceType.cloud115,
        title: 'Completed device copy',
        extension: 'flac',
        fileName: 'cold-copy.flac',
        fileSize: body.length,
        sha1: sha1.convert(body).toString(),
      );
      final seed = OfflineDownloadManager(
        directory: Directory(p.join(coldDirectory.path, 'offline_audio')),
        accountId: () => 'owner-account',
        sessionEpoch: () => 0,
        authorizationGeneration: () => 11,
        resolveSource: (track, _) async => PlaybackSource(
          trackId: track.id,
          uri: Uri.parse('https://fixture.invalid/audio'),
        ),
        clientFactory: () =>
            MockClient((_) async => http.Response.bytes(body, 200)),
      );
      await seed.enqueue(coldTrack);
      await seed.waitForIdle();
      final localTrack = seed.entries.single.localTrack;
      await seed.close();
      external = await MusicDatabase.open(
        customPath: p.join(coldDirectory.path, 'tuneberth_library.db'),
      );
      final prior = await external.acquireBackupRestoreMaintenance(
        bootId: 'old-cold-owner',
        connectionId: 'old-cold-host',
        nonce: 'old-cold-attempt',
      );
      nativeGeneration = 0;
      nativeBlocked = true;
      final coldTokens = _Tokens();
      api = _Api();
      api.profileGate = Completer<void>();
      api.profileReached = Completer<void>();
      api.profileFails = true;
      owner = await AndroidOwnerRuntime.open(
        bootId: 'cold-open-ack-runtime',
        directory: coldDirectory,
        preferences: preferences,
        tokenStore: coldTokens,
        client: api,
      );
      observer = OwnerClient(
        transport: _Transport(owner, 'cold-open-observer', coldDirectory),
      );
      connections.add(observer);
      await observer.initialize();
      await external.releaseBackupRestoreMaintenance(prior);
      openGateAck = Completer<void>();
      openGateReached = Completer<void>();
      final refreshing = maintenance(observer).refresh();
      await openGateReached!.future.timeout(const Duration(seconds: 5));
      // Native has processed the request, while its acknowledgement is delayed.
      // Ordinary Dart admission must remain shut through that uncertainty.
      expect(nativeBlocked, isFalse);
      expect(owner.requiresBackupRecovery, isTrue);
      expect(coldTokens.reads, 0);
      await expectOrdinaryBlocked(observer);
      final pending = await maintenance(observer).status();
      expect(pending.recoveryRequired, isTrue);
      expect(pending.persistentBlocked, isFalse);
      openGateAck!.complete();
      final ready = await refreshing;
      expect(ready.recoveryRequired, isFalse);
      expect(ready.persistentBlocked, isFalse);
      expect(owner.requiresBackupRecovery, isFalse);
      expect(owner.downloads.executionPermitted, isFalse);
      expect(
        await observer.call('downloads.page', {
          'snapshotId': null,
          'offset': 0,
        }),
        isNotEmpty,
      );
      // The durable store read may complete while profile I/O is still gated.
      // Download projection is device-ready without borrowing that generation
      // as a confirmed account or giving cloud IDs a cache shortcut.
      await api.profileReached!.future.timeout(const Duration(seconds: 5));
      final facade = OfflineOwnerDownloads(
        NativeOfflineOwnerConnection(observer),
      );
      addTearDown(() async {
        await facade.detach();
        facade.dispose();
      });
      await facade.refresh();
      expect(facade.connectionState, OfflineConnectionState.ready);
      expect(facade.entries.single.isComplete, isTrue);
      expect(facade.entryFor(coldTrack), isNull);
      expect(
        (await facade.resolveLocalSource(localTrack))?.uri,
        Uri.file(localTrack.filePath),
      );
      final unknownConnection = owner.endpoint.attach();
      final unknown = await unknownConnection.readPage();
      await unknownConnection.releaseSnapshot(unknown.snapshotId);
      await unknownConnection.detach();
      expect(unknown.identity.accountScopeKnown, isFalse);
      expect(unknown.identity.accountId, isNull);
      expect(unknown.identity.authorizationGeneration, 0);
      expect(owner.account.authorizationGeneration, 11);
      final denied = owner.endpoint.attach();
      await expectLater(
        denied.execute(
          OfflineOwnerCommand(
            commandId: 'cold-cloud',
            identity: unknown.identity,
            operation: OfflineOwnerOperation.resolveLocalSource,
            tracks: [coldTrack],
          ),
        ),
        throwsA(isA<OfflineOwnerProtocolException>()),
      );
      await denied.detach();
      api.profileGate!.complete();
      await _until(() => owner.account.status == AuthStatus.error);
      await facade.refresh();
      expect(facade.connectionState, OfflineConnectionState.ready);
      expect(facade.entryFor(coldTrack), isNull);
      expect(
        (await facade.resolveLocalSource(localTrack))?.uri,
        Uri.file(localTrack.filePath),
      );
      api.profileGate = Completer<void>();
      api.profileReached = Completer<void>();
      api.profileFails = false;
      final restoring = observer.call('account.restore', {});
      await api.profileReached!.future.timeout(const Duration(seconds: 5));
      await facade.refresh();
      expect(facade.connectionState, OfflineConnectionState.ready);
      expect(facade.entryFor(coldTrack), isNull);
      api.profileGate!.complete();
      await restoring.timeout(const Duration(seconds: 5));
      await facade.refresh();
      expect(facade.connectionState, OfflineConnectionState.ready);
      expect(facade.entryFor(coldTrack)?.isComplete, isTrue);
      expect(
        (await facade.resolveLocalSource(coldTrack))?.uri,
        Uri.file(localTrack.filePath),
      );
      expect(api.sourceRequests, 0);
    },
  );

  test('detach cannot bypass an unconfirmed host finish through maintenance refresh', () async {
    const hostId = 'host-retained-after-acquire-detach';
    await owner.downloads.enqueue(
      const MusicTrack(
        id: '115:detach-host',
        sourceId: 'detach-host',
        sourceType: MusicSourceType.cloud115,
        title: 'Detached maintenance host',
        extension: 'flac',
        pickCode: 'detach-host',
        fileSize: 131072,
      ),
    );
    final snapshot = await owner.downloads.readCurrentSchedule();
    api.profileGate = Completer<void>();
    api.profileReached = Completer<void>();
    final starting = owner.startSystemHost(
      hostId: hostId,
      mode: 'network',
      snapshot: snapshot,
    );
    await api.profileReached!.future.timeout(const Duration(seconds: 5));
    finishHostBlocked = true;
    final acquiring = maintenance(host).acquire(nonce: 'detach-failed-host');
    final rejected = expectLater(
      acquiring,
      throwsA(isA<OwnerUnavailableException>()),
    );
    await _until(() => owner.requiresBackupRecovery);
    api.profileGate!.complete();
    await starting.timeout(const Duration(seconds: 5));
    await rejected.timeout(const Duration(seconds: 5));
    expect((await external.getBackupRestoreMaintenance()).activeLease, isNull);
    await host.close();
    final beforeRefresh = calls
        .where(
          (call) => call.method == 'finishHost' && call.arguments == hostId,
        )
        .length;
    await expectLater(
      maintenance(observer).refresh(),
      throwsA(isA<OwnerUnavailableException>()),
    );
    final failedRefresh = calls
        .where(
          (call) => call.method == 'finishHost' && call.arguments == hostId,
        )
        .length;
    expect(failedRefresh, greaterThan(beforeRefresh));
    expect(owner.requiresBackupRecovery, isTrue);
    expect(nativeBlocked, isTrue);
    expect(owner.downloads.executionPermitted, isFalse);
    expect((await external.getBackupRestoreMaintenance()).activeLease, isNull);
    await expectOrdinaryBlocked(observer);
    finishHostBlocked = false;
    final status = await maintenance(observer).refresh();
    expect(
      calls
          .where(
            (call) => call.method == 'finishHost' && call.arguments == hostId,
          )
          .length,
      greaterThan(failedRefresh),
    );
    expect(status.recoveryRequired, isFalse);
    expect(status.persistentBlocked, isFalse);
    expect(owner.requiresBackupRecovery, isFalse);
    expect(nativeBlocked, isFalse);
    expect(owner.downloads.executionPermitted, isFalse);
    expect(api.sourceRequests, 0);
    expect(
      await observer.call('downloads.page', {'snapshotId': null, 'offset': 0}),
      isNotEmpty,
    );
  });

  test('release retry confirms a host delivered before the lost open acknowledgement', () async {
    const hostId = 'repair-delivered-before-lost-open-ack';
    int finishes() => calls
        .where(
          (call) => call.method == 'finishHost' && call.arguments == hostId,
        )
        .length;
    final control = maintenance(host);
    final lease = await control.acquire(nonce: 'open-delivered-host');
    finishHostBlocked = true;
    lostOpenAcks = 1;
    onNativeOpen = () async {
      // Native can send a host immediately after sending its success ACK,
      // before this isolate has processed that ACK (or learns it was lost).
      await owner.startSystemHost(hostId: hostId, mode: 'repair');
      await _until(() => finishes() > 0);
    };
    await expectLater(
      control.release(lease),
      throwsA(isA<OwnerUnavailableException>()),
    );
    expect(nativeBlocked, isTrue);
    expect(owner.requiresBackupRecovery, isTrue);
    expect((await external.getBackupRestoreMaintenance()).activeLease, isNull);
    final firstFinishes = finishes();
    expect(firstFinishes, greaterThan(0));
    await expectLater(
      control.release(lease),
      throwsA(isA<OwnerUnavailableException>()),
    );
    final failedRetryFinishes = finishes();
    expect(failedRetryFinishes, greaterThan(firstFinishes));
    expect(nativeBlocked, isTrue);
    await expectOrdinaryBlocked(observer);
    finishHostBlocked = false;
    final status = await control.release(lease);
    expect(finishes(), greaterThan(failedRetryFinishes));
    expect(status.recoveryRequired, isFalse);
    expect(status.persistentBlocked, isFalse);
    expect(nativeBlocked, isFalse);
    expect(owner.downloads.executionPermitted, isFalse);
    expect(api.sourceRequests, 0);
  });
}
