import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:path/path.dart' as p;
import 'package:tuneberth/core/auth/auth_tokens.dart';
import 'package:tuneberth/core/auth/cloud115_user.dart';
import 'package:tuneberth/core/auth/token_store.dart';
import 'package:tuneberth/core/network/open115_client.dart';
import 'package:tuneberth/core/network/open115_models.dart';
import 'package:tuneberth/core/owner/android_owner_runtime.dart';
import 'package:tuneberth/core/owner/owner_rpc.dart';
import 'package:tuneberth/core/owner/owner_wire.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/offline/domain/offline_download.dart';
import 'package:tuneberth/features/offline/domain/offline_schedule_outbox.dart';
import 'package:tuneberth/features/offline/data/offline_directory_lease.dart';

final class _RealHttpOverrides extends HttpOverrides {}

final class _DiskFailure extends IOOverrides {
  bool armed = false;
  @override
  File createFile(String path) {
    final file = super.createFile(path);
    return path.endsWith('manifest.json.tmp')
        ? _ManifestFile(file, () => armed)
        : file;
  }
}

final class _ManifestFile implements File {
  _ManifestFile(this.file, this.shouldFail);
  final File file;
  final bool Function() shouldFail;
  @override
  String get path => file.path;
  @override
  Future<File> writeAsString(
    String contents, {
    FileMode mode = FileMode.write,
    Encoding encoding = utf8,
    bool flush = false,
  }) {
    if (shouldFail()) {
      throw const FileSystemException('Injected checkpoint failure');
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

final class _Store implements AuthorizationTokenStore {
  AuthTokens? tokens = const AuthTokens(
    accessToken: 'fixture-access',
    refreshToken: 'fixture-refresh',
  );
  @override
  int? authorizationGeneration = 9;
  @override
  Future<AuthTokens?> read() async => tokens;
  @override
  Future<void> write(AuthTokens tokens) async => this.tokens = tokens;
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

final class _Client extends Open115Client {
  _Client()
    : super(
        httpClient: MockClient(
          (_) async => throw StateError('Unexpected network'),
        ),
        minRequestInterval: Duration.zero,
      );
  final profileEntered = StreamController<void>.broadcast(sync: true);
  Completer<void>? profileGate;
  bool disposed = false;
  Uri? audioUri;
  int sourceResolutions = 0;
  @override
  Future<Cloud115User> getUserInfo(String accessToken) async {
    profileEntered.add(null);
    await profileGate?.future;
    return const Cloud115User(userId: 'alice', userName: 'Alice');
  }

  @override
  Future<Open115DeviceCode> authDeviceCode({
    String clientId = 'fixture',
    String? codeVerifier,
  }) async => const Open115DeviceCode(
    uid: 'qr',
    time: 1,
    sign: 'safe-fixture',
    qrCodeContent: 'fixture:qr',
    codeVerifier: 'fixture-verifier',
  );
  @override
  Future<Open115DownloadInfo> getDownloadUrl({
    required String accessToken,
    required String pickCode,
    String? expectedFileId,
    String? ua,
  }) async {
    sourceResolutions++;
    return Open115DownloadInfo(
      fileId: expectedFileId!,
      fileName: 'fixture.flac',
      fileSize: 131072,
      pickCode: pickCode,
      url: audioUri!,
      userAgent: 'runtime-fixture',
    );
  }

  @override
  void dispose() {
    disposed = true;
    super.dispose();
  }
}

Future<void> _until(
  bool Function() predicate, {
  Object? Function()? diagnostic,
}) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (!predicate()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('Runtime did not settle: ${diagnostic?.call()}');
    }
    await Future<void>.delayed(const Duration(milliseconds: 2));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('tuneberth/owner_runtime');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final reports = <bool>[];
  final nativeCalls = <MethodCall>[];
  Completer<void>? acquireGate;
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    reports.clear();
    nativeCalls.clear();
    acquireGate = null;
    messenger.setMockMethodCallHandler(channel, (call) async {
      nativeCalls.add(call);
      if (call.method == 'active') {
        reports.add(call.arguments as bool);
        if (call.arguments == true) await acquireGate?.future;
      }
      return null;
    });
  });
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  Future<AndroidOwnerRuntime> openHostFixture(_Client client) async {
    final directory = await Directory.systemTemp.createTemp(
      'tuneberth_runtime_system_host_',
    );
    final runtime = await AndroidOwnerRuntime.open(
      bootId: 'runtime',
      directory: directory,
      client: client,
      tokenStore: _Store(),
    );
    addTearDown(() async {
      await runtime.close();
      await client.profileEntered.close();
      await directory.delete(recursive: true);
    });
    await runtime.account.restore();
    await _until(() => reports.isNotEmpty && reports.last == false);
    await runtime.downloads.enqueue(
      const MusicTrack(
        id: '115:lease',
        sourceId: 'lease',
        sourceType: MusicSourceType.cloud115,
        title: 'Host fence',
        extension: 'flac',
        pickCode: 'lease',
        fileSize: 131072,
      ),
    );
    await _until(() => reports.last == false);
    return runtime;
  }

  test('system stop during cold restoration revokes before it can resolve a source', () async {
    final client = _Client();
    final runtime = await openHostFixture(client);
    final snapshot = await runtime.downloads.readCurrentSchedule();
    client.profileGate = Completer<void>();
    final entered = client.profileEntered.stream.first;
    final starting = runtime.startSystemHost(
      hostId: 'stopped-before-restore',
      mode: 'network',
      snapshot: snapshot,
    );
    await entered;
    final stopping = runtime.stopSystemHost('stopped-before-restore');
    expect(runtime.downloads.executionPermitted, isFalse);
    expect(client.sourceResolutions, 0);
    client.profileGate!.complete();
    await Future.wait([starting, stopping]);
    expect(client.sourceResolutions, 0);
    expect(
      runtime.downloads.entries.single.intent,
      OfflineDownloadIntent.running,
    );
    expect(runtime.downloads.entries.single.systemInterrupted, isTrue);
    expect(runtime.downloads.executionPermitted, isFalse);
  });

  test(
    'a stale job repairs registration without reviving a paused intent',
    () async {
      final client = _Client();
      final runtime = await openHostFixture(client);
      final snapshot = await runtime.downloads.readCurrentSchedule();
      await runtime.downloads.pause(runtime.downloads.entries.single.id);
      await runtime.startSystemHost(
        hostId: 'stale',
        mode: 'network',
        snapshot: snapshot,
      );
      await _until(
        () => nativeCalls.any(
          (call) => call.method == 'finishHost' && call.arguments == 'stale',
        ),
      );
      expect(client.sourceResolutions, 0);
      expect(
        runtime.downloads.entries.single.intent,
        OfflineDownloadIntent.paused,
      );
      expect(runtime.downloads.executionPermitted, isFalse);
    },
  );

  test(
    'repair reinstalls acknowledged current state without granting a transfer',
    () async {
      final client = _Client();
      final runtime = await openHostFixture(client);
      await _until(() => reports.last == false);
      expect(await runtime.downloads.readPendingSchedule(), isNull);
      final current = await runtime.downloads.readCurrentSchedule();
      nativeCalls.clear();
      await runtime.startSystemHost(hostId: 'repair', mode: 'repair');
      await _until(
        () => nativeCalls.any(
          (call) => call.method == 'finishHost' && call.arguments == 'repair',
        ),
      );
      final replacements = nativeCalls.where(
        (call) => call.method == 'replaceSchedule',
      );
      expect(replacements, isNotEmpty);
      final args = replacements.last.arguments as Map;
      final delivered = OfflineScheduleSnapshot.fromJson(
        jsonDecode(args['snapshot'] as String),
      );
      expect(delivered.revision, current.revision);
      expect(delivered.hasSameTargets(current), isTrue);
      expect(args['userInitiated'], isFalse);
      expect(client.sourceResolutions, 0);
      expect(runtime.downloads.executionPermitted, isFalse);
    },
  );

  test(
    'account restoration and QR preview never create a system execution permit',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'tuneberth_runtime_authority_',
      );
      final client = _Client();
      final store = _Store();
      final runtime = await AndroidOwnerRuntime.open(
        bootId: 'runtime',
        directory: directory,
        client: client,
        tokenStore: store,
      );
      addTearDown(() async {
        await runtime.close();
        await client.profileEntered.close();
        await directory.delete(recursive: true);
      });
      await runtime.account.restore();
      expect(runtime.downloads.executionPermitted, isFalse);
      final identity = runtime.authority.identity;
      expect(identity.accountId, 'alice');
      final entered = client.profileEntered.stream.first;
      client.profileGate = Completer<void>();
      final restoring = runtime.account.restore();
      await entered;
      expect(runtime.account.isConnected, isFalse);
      expect(runtime.authority.identity, identity);
      expect(runtime.downloads.executionPermitted, isFalse);
      client.profileGate!.complete();
      await restoring;
      await runtime.account.startQrAuth();
      expect(runtime.authority.identity, identity);
      expect(runtime.downloads.executionPermitted, isFalse);
      final disconnecting = runtime.account.disconnect();
      expect(runtime.authority.identity.accountId, isNull);
      expect(runtime.downloads.executionPermitted, isFalse);
      await disconnecting;
      expect(
        runtime.authority.identity.generation,
        greaterThan(identity.generation!),
      );
    },
  );

  test('dispatch cannot acknowledge or execute before native reference acquisition', () async {
    final directory = await Directory.systemTemp.createTemp(
      'tuneberth_runtime_acquire_',
    );
    final client = _Client();
    final runtime = await AndroidOwnerRuntime.open(
      bootId: 'runtime',
      directory: directory,
      client: client,
      tokenStore: _Store(),
    );
    await _until(() => reports.isNotEmpty && reports.last == false);
    addTearDown(() async {
      await runtime.close();
      await client.profileEntered.close();
      await directory.delete(recursive: true);
    });
    acquireGate = Completer<void>();
    final request = runtime.server.exchange(
      'ui',
      OwnerWire.frame(
        bootId: 'runtime',
        connectionId: 'ui',
        requestId: 1,
        kind: 'request',
        data: OwnerWire.message({
          'operation': 'account.disconnect',
          'payload': {},
        }),
      ),
    );
    await _until(() => reports.contains(true));
    expect(runtime.account.sessionEpoch, 0);
    acquireGate!.complete();
    final response = OwnerWire.decodeFrame(await request);
    expect(
      OwnerWire.object(OwnerWire.readMessage(OwnerWire.data(response)))['ok'],
      isTrue,
    );
    expect(runtime.account.sessionEpoch, 1);
    // Account notifications can still own a permit-drain reference after the
    // command ACK; it is released only when that real work settles.
    await _until(() => reports.last == false);
    expect(reports.last, isFalse);
  });

  test('close drains an in-flight restoration before disposing account client and database', () async {
    final directory = await Directory.systemTemp.createTemp(
      'tuneberth_runtime_restore_drain_',
    );
    final client = _Client()..profileGate = Completer<void>();
    final runtime = await AndroidOwnerRuntime.open(
      bootId: 'runtime',
      directory: directory,
      client: client,
      tokenStore: _Store(),
    );
    final entered = client.profileEntered.stream.first;
    runtime.startRestoration();
    await entered;
    var closed = false;
    final closing = runtime.close().then((_) => closed = true);
    await Future<void>.delayed(Duration.zero);
    expect(closed, isFalse);
    expect(client.disposed, isFalse);
    expect(runtime.downloads.executionPermitted, isFalse);
    client.profileGate!.complete();
    await closing;
    expect(client.disposed, isTrue);
    expect(reports.last, isFalse);
    await expectLater(
      runtime.server.exchange('ui', ''),
      throwsA(isA<OwnerUnavailableException>()),
    );
    await client.profileEntered.close();
    await directory.delete(recursive: true);
  });

  test('checkpoint failure during drain still releases client, database and directory ownership', () async {
    final overrides = _DiskFailure();
    await IOOverrides.runWithIOOverrides(() async {
      final directory = await Directory.systemTemp.createTemp(
        'tuneberth_runtime_disk_drain_',
      );
      final client = _Client();
      final runtime = await AndroidOwnerRuntime.open(
        bootId: 'runtime',
        directory: directory,
        client: client,
        tokenStore: _Store(),
      );
      overrides.armed = true;
      await expectLater(runtime.close(), throwsA(isA<FileSystemException>()));
      expect(client.disposed, isTrue);
      await expectLater(
        runtime.database.getCatalogRevision(),
        throwsA(anything),
      );
      final lease = await OfflineDirectoryLease.acquire(
        Directory(p.join(directory.path, 'offline_audio')),
      );
      await lease.release();
      expect(reports.last, isFalse);
      await client.profileEntered.close();
      await directory.delete(recursive: true);
    }, overrides);
  });

  test(
    'real runtime transfer survives UI detach and same-authority restore, then publishes owner catalog',
    () => HttpOverrides.runWithHttpOverrides(() async {
      final directory = await Directory.systemTemp.createTemp(
        'tuneberth_runtime_http_',
      );
      final bytes = List.generate(131072, (index) => index % 251);
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final transfer = Completer<void>();
      final served = Completer<void>();
      var requests = 0;
      final listener = server.listen((request) async {
        requests++;
        try {
          request.response.headers.contentType = ContentType('audio', 'flac');
          request.response.bufferOutput = false;
          request.response.contentLength = bytes.length;
          request.response.add(bytes.sublist(0, 65536));
          await request.response.flush();
          await transfer.future;
          request.response.add(bytes.sublist(65536));
          await request.response.close();
          served.complete();
        } catch (error, stack) {
          served.completeError(error, stack);
        }
      });
      final client = _Client()
        ..audioUri = Uri.parse('http://127.0.0.1:${server.port}/audio');
      final runtime = await AndroidOwnerRuntime.open(
        bootId: 'runtime',
        directory: directory,
        client: client,
        tokenStore: _Store(),
      );
      addTearDown(() async {
        if (!transfer.isCompleted) transfer.complete();
        await runtime.close();
        await server.close(force: true);
        await listener.cancel();
        await client.profileEntered.close();
        await directory.delete(recursive: true);
      });
      await runtime.account.restore();
      await _until(() => reports.isNotEmpty && reports.last == false);
      expect(runtime.downloads.executionPermitted, isFalse);
      final track = MusicTrack(
        id: '115:fixture',
        sourceId: 'fixture',
        sourceType: MusicSourceType.cloud115,
        title: 'Runtime transfer',
        extension: 'flac',
        pickCode: 'fixture',
        fileSize: bytes.length,
        sha1: sha1.convert(bytes).toString(),
      );
      await runtime.downloads.enqueue(track);
      expect(requests, 0);
      expect(client.sourceResolutions, 0);
      await runtime.startSystemHost(
        hostId: 'system-transfer',
        mode: 'network',
        snapshot: await runtime.downloads.readCurrentSchedule(),
      );
      await _until(
        () => runtime.downloads.entries.single.receivedBytes >= 65536,
        diagnostic: () => (
          requests: requests,
          status: runtime.downloads.entries.single.status,
          error: runtime.downloads.entries.single.errorMessage,
        ),
      );
      // Establish and release a real wire lease while the worker owns the
      // confirmed native activity reference independently from that UI.
      await runtime.server.exchange(
        'ui',
        OwnerWire.frame(
          bootId: 'runtime',
          connectionId: 'ui',
          requestId: 1,
          kind: 'request',
          data: OwnerWire.message({
            'operation': 'account.snapshot',
            'payload': {},
          }),
        ),
      );
      await runtime.server.detach('ui');
      expect(reports.last, isTrue);
      final restoringEntered = client.profileEntered.stream.first;
      client.profileGate = Completer<void>();
      final restoring = runtime.account.restore();
      await restoringEntered;
      expect(
        runtime.downloads.entries.single.status,
        OfflineDownloadStatus.downloading,
      );
      expect(runtime.downloads.executionPermitted, isTrue);
      client.profileGate!.complete();
      await restoring;
      transfer.complete();
      await served.future;
      await _until(
        () => runtime.downloads.entries.single.isComplete,
        diagnostic: () => (
          status: runtime.downloads.entries.single.status,
          error: runtime.downloads.entries.single.errorMessage,
        ),
      );
      expect(requests, 1);
      final offline = await runtime.database.getTracksBySource(
        MusicSourceType.offline,
      );
      expect(offline.single.id, runtime.downloads.entries.single.localTrack.id);
      expect(await File(offline.single.filePath).readAsBytes(), bytes);
      await _until(() => reports.last == false);
    }, _RealHttpOverrides()),
  );
}
