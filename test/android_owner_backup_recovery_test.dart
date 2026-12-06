import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
// Exercise acknowledged preference failure, rather than a fake restore service.
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:tuneberth/core/auth/auth_tokens.dart';
import 'package:tuneberth/core/auth/cloud115_user.dart';
import 'package:tuneberth/core/auth/token_store.dart';
import 'package:tuneberth/core/backup/backup_archive.dart';
import 'package:tuneberth/core/backup/backup_restore_service.dart';
import 'package:tuneberth/core/network/open115_client.dart';
import 'package:tuneberth/core/owner/android_owner_runtime.dart';
import 'package:tuneberth/core/owner/owner_client.dart';
import 'package:tuneberth/core/owner/owner_rpc.dart';
import 'package:tuneberth/core/storage/app_preferences.dart';
import 'package:tuneberth/core/storage/music_database.dart';
import 'package:tuneberth/core/storage/music_database_snapshot.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/offline/data/offline_directory_lease.dart';
import 'package:tuneberth/features/offline/domain/offline_schedule_outbox.dart';

final class _ManifestWriteFailure extends IOOverrides {
  bool armed = true;
  int attempts = 0;

  @override
  File createFile(String path) {
    final file = super.createFile(path);
    return path.endsWith('manifest.json.tmp')
        ? _ManifestFile(file, this)
        : file;
  }
}

final class _ManifestFile implements File {
  _ManifestFile(this.file, this.failure);
  final File file;
  final _ManifestWriteFailure failure;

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
    if (failure.armed) {
      throw const FileSystemException('Injected cold manifest write failure');
    }
    await file.writeAsString(
      contents,
      mode: mode,
      encoding: encoding,
      flush: flush,
    );
    return file;
  }

  @override
  Future<File> rename(String path) => file.rename(path);
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _PreferencesStore extends InMemorySharedPreferencesStore {
  _PreferencesStore() : super.empty();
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
    accessToken: 'cold-fixture-access',
    refreshToken: 'cold-fixture-refresh',
  );
  int reads = 0;
  int clears = 0;
  @override
  int? authorizationGeneration = 3;
  @override
  Future<AuthTokens?> read() async {
    reads++;
    return tokens;
  }

  @override
  Future<void> write(AuthTokens value) async => tokens = value;
  @override
  Future<void> clear() async {
    clears++;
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
  int profiles = 0;
  bool disposed = false;
  @override
  Future<Cloud115User> getUserInfo(String accessToken) async {
    profiles++;
    return const Cloud115User(userId: 'cold-user', userName: 'Cold user');
  }

  @override
  void dispose() {
    disposed = true;
    super.dispose();
  }
}

/// Runs the production client framing/ACK/error path against the real server.
final class _LoopbackTransport implements OwnerTransport {
  _LoopbackTransport(this.runtime, this.directory);
  final AndroidOwnerRuntime runtime;
  final Directory directory;
  @override
  Stream<String> get events => const Stream.empty();
  @override
  Stream<void> get disconnects => const Stream.empty();
  @override
  Future<OwnerHandshake> attach() async => OwnerHandshake(
    bootId: runtime.bootId,
    connectionId: 'recovery-ui',
    filesPath: directory.path,
    cachePath: directory.path,
  );
  @override
  Future<String> exchange(String frame) =>
      runtime.server.exchange('recovery-ui', frame);
  @override
  Future<void> detach() => runtime.server.detach('recovery-ui');
}

Future<void> _until(bool Function() predicate) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (!predicate()) {
    if (DateTime.now().isAfter(deadline)) fail('Owner did not settle');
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
  late _PreferencesStore preferenceStore;
  late _Tokens tokens;
  late _Api api;
  AndroidOwnerRuntime? runtime;
  OwnerClient? rpc;
  final calls = <MethodCall>[];
  Completer<void>? activeGate;
  Completer<void>? activeReached;
  bool? acknowledgedActivity;
  var repairFailures = 0;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    preferenceStore = _PreferencesStore();
    SharedPreferencesStorePlatform.instance = preferenceStore;
    preferences = await AppPreferences.load();
    directory = await Directory.systemTemp.createTemp(
      'tuneberth-cold-recovery-',
    );
    external = await MusicDatabase.open(
      customPath: p.join(directory.path, 'tuneberth_library.db'),
    );
    // Empty-manifest initialization would remove this catalog projection.
    // Its survival proves initialization/catalog publication did not run.
    await external.upsertTracks(const [
      MusicTrack(
        id: 'offline:sentinel',
        sourceId: 'sentinel',
        sourceType: MusicSourceType.offline,
        title: '未初始化时保留',
        filePath: '/fixture/offline.flac',
      ),
    ]);
    tokens = _Tokens();
    api = _Api();
    runtime = null;
    rpc = null;
    calls.clear();
    activeGate = null;
    activeReached = null;
    acknowledgedActivity = null;
    repairFailures = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      if (call.method == 'installScheduleRepair' && repairFailures > 0) {
        repairFailures--;
        throw PlatformException(code: 'injected_repair_registration_failure');
      }
      if (call.method == 'active' && call.arguments == true) {
        if (!(activeReached?.isCompleted ?? true)) activeReached!.complete();
        await activeGate?.future;
      }
      if (call.method == 'active') {
        acknowledgedActivity = call.arguments as bool;
      }
      return null;
    });
  });

  tearDown(() async {
    if (activeGate != null && !activeGate!.isCompleted) activeGate!.complete();
    await rpc?.close();
    if (runtime != null) {
      await runtime!.close();
    } else {
      api.dispose();
    }
    await external.close();
    await directory.delete(recursive: true);
    messenger.setMockMethodCallHandler(channel, null);
  });

  Future<BackupRestoreMaintenanceLease> reserve() =>
      external.acquireBackupRestoreMaintenance(
        bootId: 'prior-owner',
        connectionId: 'prior-ui',
        nonce: 'prior-attempt',
      );

  Future<AndroidOwnerRuntime> open() async {
    final opened = await AndroidOwnerRuntime.open(
      bootId: 'cold-owner',
      directory: directory,
      preferences: preferences,
      tokenStore: tokens,
      client: api,
    );
    runtime = opened;
    rpc = OwnerClient(transport: _LoopbackTransport(opened, directory));
    await rpc!.initialize();
    return opened;
  }

  Future<void> expectCold(int catalogRevision) async {
    expect(runtime!.requiresBackupRecovery, isTrue);
    expect(
      await Directory(p.join(directory.path, 'offline_audio')).exists(),
      isFalse,
    );
    expect(await external.getCatalogRevision(), catalogRevision);
    expect(await external.getTrackById('offline:sentinel'), isNotNull);
    expect(tokens.reads, 0);
    expect(api.profiles, 0);
    expect(calls.where((call) => call.method == 'replaceSchedule'), isEmpty);
    expect(runtime!.downloads.executionPermitted, isFalse);
  }

  Future<BackupRestoreService> createPending() async {
    final archive = BackupArchive(
      sourceLibraryId: '0123456789abcdef0123456789abcdef',
      createdAtMillis: 100,
      database: MusicDatabaseBackupSnapshot(
        catalogRevision: 0,
        localRevision: 0,
        tracks: const [
          BackupTrackRecord(
            track: MusicTrack(
              id: 'local:restore',
              sourceId: '/old/restore.flac',
              sourceType: MusicSourceType.local,
              title: '待关联歌曲',
            ),
            updatedAtMillis: 1,
          ),
        ],
        favorites: const [],
        playlists: const [],
        playlistItems: const [],
        history: const [],
        localRoots: const [],
        reservedIdentityIds: const {},
      ),
      preferences: await preferences.exportSnapshot(),
    );
    final restore = BackupRestoreService(
      database: external,
      preferences: preferences,
    );
    preferenceStore.failMuted = true;
    await expectLater(
      restore.apply(await restore.preview(archive)),
      throwsA(isA<BackupRestoreException>()),
    );
    preferenceStore.failMuted = false;
    final state = await external.getBackupRestoreMaintenance();
    expect(state.activeLease, isNull);
    expect(state.pendingDigest, isNotNull);
    return restore;
  }

  test(
    'reservation blocks cold catalog, restoration and serialized ordinary RPCs',
    () async {
      final lease = await reserve();
      final revision = await external.getCatalogRevision();
      final owner = await open();
      owner.startRestoration();
      await expectCold(revision);
      expect(await rpc!.call('maintenance.status', {}), {
        'recoveryRequired': true,
        'persistentBlocked': true,
      });
      for (final (operation, payload) in <(String, Map<String, Object?>)>[
        ('downloads.page', {'snapshotId': null, 'offset': 0}),
        ('downloads.execute', {'operation': 'quota'}),
        ('account.restore', {}),
        ('account.setAppId', {'value': '12345'}),
        ('account.startQr', {}),
        ('gateway.getTrack', {'trackId': '115:fixture'}),
      ]) {
        await expectLater(
          rpc!.call(operation, payload),
          throwsA(isA<OwnerUnavailableException>()),
          reason: operation,
        );
      }
      await expectCold(revision);
      expect((await external.getBackupRestoreMaintenance()).activeLease, lease);
    },
  );

  test('cold account snapshot and revocations remain usable without initialization', () async {
    await reserve();
    final revision = await external.getCatalogRevision();
    await open();
    expect(await rpc!.call('account.snapshot', {}), isNotEmpty);
    await rpc!.call('account.cancelAuthorizing', {});
    await rpc!.call('account.disconnect', {});
    expect(tokens.clears, greaterThan(0));
    await expectCold(revision);
    expect((await external.getBackupRestoreMaintenance()).blocked, isTrue);
  });

  test(
    'pending preference journal keeps system hosts cold and refresh closed',
    () async {
      await createPending();
      final revision = await external.getCatalogRevision();
      final owner = await open();
      for (final mode in ['repair', 'network', 'uidt']) {
        await owner.startSystemHost(
          hostId: 'cold-$mode',
          mode: mode,
          snapshot: mode == 'repair'
              ? null
              : OfflineScheduleSnapshot(revision: 1, targets: const []),
        );
        expect(
          calls.any(
            (call) =>
                call.method == 'finishHost' && call.arguments == 'cold-$mode',
          ),
          isTrue,
        );
      }
      expect(await owner.refreshBackupRecovery(), isFalse);
      expect(await owner.refreshBackupRecovery(), isFalse);
      expect(await rpc!.call('maintenance.refresh', {}), {
        'recoveryRequired': true,
        'persistentBlocked': true,
      });
      await expectCold(revision);
      expect(calls.where((call) => call.method == 'failed'), isEmpty);
      expect(await external.getPendingBackupRestore(), isNotNull);
    },
  );

  test(
    'closing a cold owner never initializes and closes its database connection',
    () async {
      final lease = await reserve();
      final revision = await external.getCatalogRevision();
      final owner = await open();
      await rpc!.close();
      rpc = null;
      await owner.close();
      expect(api.disposed, isTrue);
      expect(
        await Directory(p.join(directory.path, 'offline_audio')).exists(),
        isFalse,
      );
      expect(await external.getCatalogRevision(), revision);
      expect((await external.getBackupRestoreMaintenance()).activeLease, lease);
      await expectLater(owner.database.getCatalogRevision(), throwsA(anything));
      expect(tokens.reads, 0);
      expect(calls.where((call) => call.method == 'replaceSchedule'), isEmpty);
      await external.releaseBackupRestoreMaintenance(lease);
      await external.createPlaylist('Owner连接已关闭');
    },
  );

  test(
    'explicit refresh opens once after external reservation release',
    () async {
      final lease = await reserve();
      final owner = await open();
      expect(await owner.refreshBackupRecovery(), isFalse);
      await external.releaseBackupRestoreMaintenance(lease);
      expect(await rpc!.call('maintenance.refresh', {}), {
        'recoveryRequired': false,
        'persistentBlocked': false,
      });
      // Entering getUserInfo precedes the connected identity notification. A
      // download snapshot needs the confirmed authorization generation.
      await _until(() => owner.account.isConnected);
      expect(api.profiles, 1);
      expect(owner.requiresBackupRecovery, isFalse);
      expect(
        await Directory(p.join(directory.path, 'offline_audio')).exists(),
        isTrue,
      );
      expect(await external.getTrackById('offline:sentinel'), isNull);
      expect(await rpc!.call('maintenance.status', {}), {
        'recoveryRequired': false,
        'persistentBlocked': false,
      });
      final revision = await external.getCatalogRevision();
      for (var i = 0; i < 3; i++) {
        expect(await owner.refreshBackupRecovery(), isTrue);
      }
      expect(tokens.reads, 1);
      expect(api.profiles, 1);
      expect(await external.getCatalogRevision(), revision);
      // Connected identity can precede the restoring session's revocation
      // checkpoint and final download invalidation. A page intentionally
      // rejects a revision changing across its catalog read. Wait for the
      // actual tracked restoration/permit/schedule activity to acknowledge
      // idle before requiring one stable snapshot; do not retry a failed RPC.
      await _until(() => acknowledgedActivity == false);
      expect(
        await rpc!.call('downloads.page', {'snapshotId': null, 'offset': 0}),
        isNotEmpty,
      );
    },
  );

  test('completing pending journal needs explicit refresh and preserves imported rows', () async {
    final restore = await createPending();
    final owner = await open();
    expect(await owner.refreshBackupRecovery(), isFalse);
    await restore.recoverPending();
    expect((await external.getBackupRestoreMaintenance()).blocked, isFalse);
    expect(owner.requiresBackupRecovery, isTrue);
    await expectLater(
      rpc!.call('downloads.page', {'snapshotId': null, 'offset': 0}),
      throwsA(isA<OwnerUnavailableException>()),
    );
    expect(await owner.refreshBackupRecovery(), isTrue);
    await _until(() => api.profiles == 1);
    final tracks = (await external.getBackupSnapshot()).tracks;
    expect(tracks, hasLength(1));
    expect(tracks.single.track.needsRelink, isTrue);
    expect(await external.getPendingBackupRestore(), isNull);
    expect(await owner.refreshBackupRecovery(), isTrue);
    expect(tokens.reads, 1);
  });

  test('concurrent refresh stays gated until native acquisition and shares initialization', () async {
    final lease = await reserve();
    final owner = await open();
    await external.releaseBackupRestoreMaintenance(lease);
    activeGate = Completer<void>();
    activeReached = Completer<void>();
    final first = owner.refreshBackupRecovery();
    final second = owner.refreshBackupRecovery();
    await activeReached!.future.timeout(const Duration(seconds: 5));
    expect(owner.requiresBackupRecovery, isTrue);
    await expectLater(
      rpc!.call('downloads.page', {'snapshotId': null, 'offset': 0}),
      throwsA(isA<OwnerUnavailableException>()),
    );
    activeGate!.complete();
    expect(await first, isTrue);
    expect(await second, isTrue);
    await _until(() => api.profiles == 1);
    expect(owner.requiresBackupRecovery, isFalse);
    expect(tokens.reads, 1);
  });

  test(
    'close withdraws refresh before a held native acquisition can initialize',
    () async {
      final lease = await reserve();
      final revision = await external.getCatalogRevision();
      final owner = await open();
      await external.releaseBackupRestoreMaintenance(lease);
      activeGate = Completer<void>();
      activeReached = Completer<void>();
      final refreshing = owner.refreshBackupRecovery();
      await activeReached!.future.timeout(const Duration(seconds: 5));
      var closed = false;
      final closing = owner.close().then((_) => closed = true);
      expect(owner.requiresBackupRecovery, isTrue);
      await expectLater(
        owner.refreshBackupRecovery(),
        throwsA(isA<OwnerUnavailableException>()),
      );
      await expectLater(
        rpc!.call('downloads.page', {'snapshotId': null, 'offset': 0}),
        throwsA(isA<OwnerUnavailableException>()),
      );
      await Future<void>.delayed(Duration.zero);
      expect(closed, isFalse);
      expect(api.disposed, isFalse);
      expect(tokens.reads, 0);
      expect(
        await Directory(p.join(directory.path, 'offline_audio')).exists(),
        isFalse,
      );
      activeGate!.complete();
      expect(await refreshing, isFalse);
      await closing;
      expect(closed, isTrue);
      expect(api.disposed, isTrue);
      expect(tokens.reads, 0);
      expect(api.profiles, 0);
      expect(await external.getCatalogRevision(), revision);
      expect(await external.getTrackById('offline:sentinel'), isNotNull);
      expect(
        await Directory(p.join(directory.path, 'offline_audio')).exists(),
        isFalse,
      );
      expect(calls.where((call) => call.method == 'replaceSchedule'), isEmpty);
      await expectLater(owner.database.getCatalogRevision(), throwsA(anything));
    },
  );

  test('failed cold initialization remains gated and cannot create another writer', () async {
    final lease = await reserve();
    final revision = await external.getCatalogRevision();
    final owner = await open();
    final manager = owner.downloads;
    await external.releaseBackupRestoreMaintenance(lease);
    final failure = _ManifestWriteFailure();
    await IOOverrides.runWithIOOverrides(() async {
      await expectLater(
        owner.refreshBackupRecovery(),
        throwsA(isA<FileSystemException>()),
      );
      expect(failure.attempts, 1);
      expect(owner.requiresBackupRecovery, isTrue);
      expect(await rpc!.call('maintenance.status', {}), {
        'recoveryRequired': true,
        'persistentBlocked': false,
      });
      await expectLater(
        rpc!.call('downloads.page', {'snapshotId': null, 'offset': 0}),
        throwsA(isA<OwnerUnavailableException>()),
      );
      // Releasing the directory owner after failed initialization is necessary,
      // but it must not authorize this same failed manager to start over.
      final directoryLease = await OfflineDirectoryLease.acquire(
        Directory(p.join(directory.path, 'offline_audio')),
      );
      await directoryLease.release();
      failure.armed = false;
      for (var i = 0; i < 2; i++) {
        await expectLater(
          owner.refreshBackupRecovery(),
          throwsA(isA<FileSystemException>()),
        );
      }
      expect(identical(owner.downloads, manager), isTrue);
      expect(failure.attempts, 1);
      expect(owner.requiresBackupRecovery, isTrue);
      expect(tokens.reads, 0);
      expect(api.profiles, 0);
      expect(await external.getCatalogRevision(), revision);
      expect(await external.getTrackById('offline:sentinel'), isNotNull);
      expect(
        await File(p.join(directory.path, 'offline_audio', 'manifest.json'))
            .exists(),
        isFalse,
      );
      expect(calls.where((call) => call.method == 'replaceSchedule'), isEmpty);
      await rpc!.close();
      rpc = null;
      // Shutdown reports the cached real initialization failure while still
      // closing every confirmed resource; it cannot conceal a surviving owner.
      await expectLater(owner.close(), throwsA(isA<FileSystemException>()));
      expect(api.disposed, isTrue);
      await expectLater(owner.database.getCatalogRevision(), throwsA(anything));
      runtime = null;
    }, failure);
  });

  test('explicit refresh retries transient repair registration without reinitializing storage', () async {
    final lease = await reserve();
    final owner = await open();
    final manager = owner.downloads;
    await external.releaseBackupRestoreMaintenance(lease);
    repairFailures = 1;
    await expectLater(
      owner.refreshBackupRecovery(),
      throwsA(
        isA<PlatformException>().having(
          (error) => error.code,
          'injected platform failure',
          'injected_repair_registration_failure',
        ),
      ),
    );
    expect(owner.requiresBackupRecovery, isTrue);
    expect(identical(owner.downloads, manager), isTrue);
    expect(tokens.reads, 0);
    expect(api.profiles, 0);
    expect(await external.getTrackById('offline:sentinel'), isNull);
    expect(
      await File(p.join(directory.path, 'offline_audio', 'manifest.json'))
          .exists(),
      isTrue,
    );
    expect(
      calls.where((call) => call.method == 'installScheduleRepair'),
      hasLength(1),
    );
    expect(calls.where((call) => call.method == 'replaceSchedule'), isEmpty);
    await expectLater(
      rpc!.call('downloads.page', {'snapshotId': null, 'offset': 0}),
      throwsA(isA<OwnerUnavailableException>()),
    );
    // A second initialization would republish the empty manifest and remove
    // this new offline projection. A retry of registration must not do so.
    await external.upsertTracks(const [
      MusicTrack(
        id: 'offline:after-repair-failure',
        sourceId: 'after-repair-failure',
        sourceType: MusicSourceType.offline,
        title: '目录初始化不得重复发布',
        filePath: '/fixture/after-repair-failure.flac',
      ),
    ]);
    final initializedRevision = await external.getCatalogRevision();
    expect(await owner.refreshBackupRecovery(), isTrue);
    await _until(() => owner.account.isConnected);
    expect(owner.requiresBackupRecovery, isFalse);
    expect(identical(owner.downloads, manager), isTrue);
    expect(tokens.reads, 1);
    expect(api.profiles, 1);
    expect(await external.getCatalogRevision(), initializedRevision);
    expect(
      await external.getTrackById('offline:after-repair-failure'),
      isNotNull,
    );
    expect(
      calls.where((call) => call.method == 'installScheduleRepair'),
      hasLength(2),
    );
    expect(calls.where((call) => call.method == 'replaceSchedule'), isNotEmpty);
    expect(await owner.refreshBackupRecovery(), isTrue);
    expect(
      calls.where((call) => call.method == 'installScheduleRepair'),
      hasLength(2),
    );
    expect(tokens.reads, 1);
    expect(await external.getCatalogRevision(), initializedRevision);
  });

  for (final operation in ['maintenance.status', 'maintenance.refresh']) {
    test(
      '$operation rejects malformed payload without initialization',
      () async {
        final lease = await reserve();
        final revision = await external.getCatalogRevision();
        await open();
        await expectLater(
          rpc!.call(operation, {'unexpected': true}),
          throwsA(isA<OwnerUnavailableException>()),
        );
        await expectCold(revision);
        expect(
          (await external.getBackupRestoreMaintenance()).activeLease,
          lease,
        );
        expect(await rpc!.call('maintenance.status', {}), {
          'recoveryRequired': true,
          'persistentBlocked': true,
        });
      },
    );
  }
}
