import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tuneberth/core/auth/auth_tokens.dart';
import 'package:tuneberth/core/auth/cloud115_user.dart';
import 'package:tuneberth/core/auth/token_store.dart';
import 'package:tuneberth/core/network/open115_client.dart';
import 'package:tuneberth/core/network/open115_models.dart';
import 'package:tuneberth/core/owner/android_owner_runtime.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/offline/domain/offline_download.dart';
import 'package:tuneberth/features/offline/domain/offline_schedule_outbox.dart';

final class _TokenStore implements AuthorizationTokenStore {
  AuthTokens? tokens = const AuthTokens(
    accessToken: 'fixture-access',
    refreshToken: 'fixture-refresh',
  );
  @override
  int? authorizationGeneration = 9;
  @override
  Future<AuthTokens?> read() async => tokens;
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

final class _Client extends Open115Client {
  _Client()
    : super(
        httpClient: MockClient(
          (_) async => throw StateError('Unexpected HTTP'),
        ),
        minRequestInterval: Duration.zero,
      );
  Completer<void>? profileGate;
  final profileEntered = StreamController<void>.broadcast(sync: true);
  final sourceRelease = Completer<void>();
  int resolutions = 0;

  @override
  Future<Cloud115User> getUserInfo(String accessToken) async {
    profileEntered.add(null);
    await profileGate?.future;
    return const Cloud115User(userId: 'alice', userName: 'Alice');
  }

  @override
  Future<Open115DownloadInfo> getDownloadUrl({
    required String accessToken,
    required String pickCode,
    String? expectedFileId,
    String? ua,
  }) async {
    resolutions++;
    await sourceRelease.future;
    throw StateError('Controlled source withdrawal');
  }
}

Future<void> _until(bool Function() predicate) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (!predicate()) {
    if (DateTime.now().isAfter(deadline)) fail('Host race did not settle');
    await Future<void>.delayed(const Duration(milliseconds: 2));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('tuneberth/owner_runtime');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late Directory directory;
  late AndroidOwnerRuntime runtime;
  late _Client client;
  late List<OfflineScheduleSnapshot> registrations;
  late List<String> finished;

  const track = MusicTrack(
    id: '115:host-fixture',
    sourceId: 'host-fixture',
    sourceType: MusicSourceType.cloud115,
    title: 'Host fixture',
    extension: 'flac',
    pickCode: 'fixture',
    fileSize: 131072,
    sha1: 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
  );

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    registrations = [];
    finished = [];
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'replaceSchedule') {
        final value = call.arguments as Map;
        registrations.add(
          OfflineScheduleSnapshot.fromJson(
            jsonDecode(value['snapshot'] as String),
          ),
        );
      } else if (call.method == 'finishHost') {
        finished.add(call.arguments as String);
      }
      return null;
    });
    directory = await Directory.systemTemp.createTemp('tuneberth-host-race-');
    client = _Client();
    runtime = await AndroidOwnerRuntime.open(
      bootId: 'host-race',
      directory: directory,
      client: client,
      tokenStore: _TokenStore(),
    );
    await runtime.account.restore();
    await runtime.downloads.enqueue(track);
  });

  tearDown(() async {
    if (client.profileGate?.isCompleted == false) {
      client.profileGate!.complete();
    }
    if (!client.sourceRelease.isCompleted) client.sourceRelease.complete();
    await runtime.close();
    await client.profileEntered.close();
    await directory.delete(recursive: true);
    messenger.setMockMethodCallHandler(channel, null);
  });

  test('stop during cold restoration revokes synchronously and prevents later grant', () async {
    final snapshot = await runtime.downloads.readCurrentSchedule();
    final entered = client.profileEntered.stream.first;
    client.profileGate = Completer<void>();
    final starting = runtime.startSystemHost(
      hostId: 'stopped',
      mode: 'network',
      snapshot: snapshot,
    );
    await entered;
    final stopping = runtime.stopSystemHost('stopped');
    expect(runtime.downloads.executionPermitted, isFalse);
    expect(client.resolutions, 0);
    client.profileGate!.complete();
    await starting;
    await stopping;
    await runtime.downloads.waitForIdle();
    expect(runtime.downloads.executionPermitted, isFalse);
    expect(client.resolutions, 0);
    expect(
      runtime.downloads.entries.single.status,
      OfflineDownloadStatus.queued,
    );
    expect(runtime.downloads.entries.single.systemInterrupted, isTrue);
  });

  test('overlapping starts fence the old lease and late old stop preserves new host', () async {
    final snapshot = await runtime.downloads.readCurrentSchedule();
    final entered = client.profileEntered.stream.first;
    client.profileGate = Completer<void>();
    final first = runtime.startSystemHost(
      hostId: 'first',
      mode: 'network',
      snapshot: snapshot,
    );
    await entered;
    final second = runtime.startSystemHost(
      hostId: 'second',
      mode: 'network',
      snapshot: snapshot,
    );
    expect(runtime.downloads.executionPermitted, isFalse);
    expect(client.resolutions, 0);
    client.profileGate!.complete();
    await first;
    await second;
    await _until(() => client.resolutions == 1);
    expect(runtime.downloads.executionPermitted, isTrue);
    await runtime.stopSystemHost('first');
    expect(runtime.downloads.executionPermitted, isTrue);
    final stopping = runtime.stopSystemHost('second');
    expect(runtime.downloads.executionPermitted, isFalse);
    client.sourceRelease.complete();
    await stopping;
    expect(client.resolutions, 1);
  });

  test('repair reinstalls an acknowledged current schedule without execution permission', () async {
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (await runtime.downloads.readPendingSchedule() != null) {
      if (DateTime.now().isAfter(deadline)) fail('Outbox was not acknowledged');
      await Future<void>.delayed(const Duration(milliseconds: 2));
    }
    final acknowledged = await runtime.downloads.readCurrentSchedule();
    registrations.clear();
    await runtime.startSystemHost(hostId: 'repair', mode: 'repair');
    await _until(() => finished.contains('repair'));
    expect(
      registrations.any(
        (snapshot) =>
            snapshot.revision == acknowledged.revision &&
            snapshot.hasSameTargets(acknowledged),
      ),
      isTrue,
    );
    expect(await runtime.downloads.readPendingSchedule(), isNull);
    expect(runtime.downloads.executionPermitted, isFalse);
    expect(client.resolutions, 0);
    expect(
      runtime.downloads.entries.single.status,
      OfflineDownloadStatus.queued,
    );
  });
}
