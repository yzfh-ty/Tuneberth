import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
// Count durable writes across candidate hydration and publication.
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:tuneberth/core/auth/auth_session.dart';
import 'package:tuneberth/core/auth/token_store.dart';
import 'package:tuneberth/core/lifecycle/runtime_graph_lifecycle.dart';
import 'package:tuneberth/core/network/open115_client.dart';
import 'package:tuneberth/core/network/open115_gateway.dart';
import 'package:tuneberth/core/storage/app_preferences.dart';
import 'package:tuneberth/features/library/data/android_audio_open.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/library/presentation/audio_file_open_controller.dart';
import 'package:tuneberth/features/library/presentation/library_controller.dart';
import 'package:tuneberth/features/offline/domain/offline_download.dart';
import 'package:tuneberth/features/offline/domain/offline_downloads.dart';
import 'package:tuneberth/features/playback/data/media_kit_playback_engine.dart';
import 'package:tuneberth/features/playback/domain/crossfade_control.dart';
import 'package:tuneberth/features/playback/domain/playback_engine.dart';
import 'package:tuneberth/features/playback/domain/playback_session_snapshot.dart';
import 'package:tuneberth/features/playback/domain/playback_source.dart';
import 'package:tuneberth/features/playback/domain/system_media_session.dart';
import 'package:tuneberth/features/playback/presentation/crossfade_controller.dart';
import 'package:tuneberth/features/playback/presentation/playback_coordinator.dart';

const _first = MusicTrack(
  id: 'offline:activation-first',
  sourceId: 'activation-first',
  sourceType: MusicSourceType.offline,
  title: 'Old title',
  duration: Duration(minutes: 3),
  extension: 'flac',
);
const _second = MusicTrack(
  id: 'local:activation-second',
  sourceId: 'content://fixture/second',
  sourceType: MusicSourceType.local,
  title: 'Second',
  filePath: 'content://fixture/second',
  extension: 'flac',
);

PlaybackSessionSnapshot _snapshot() => PlaybackSessionSnapshot(
  queueIds: [_first.id, _second.id, _first.id],
  currentIndex: 2,
  position: const Duration(milliseconds: 65250),
  nextUpIds: [_second.id],
  shuffle: PlaybackShuffleSnapshot(
    historyIds: [_second.id, _first.id, _second.id, _first.id],
    cursor: 3,
    remainingIds: [_second.id],
  ),
);

final class _Gate {
  final entered = Completer<void>();
  final released = Completer<void>();
  Future<void> hold() {
    if (!entered.isCompleted) entered.complete();
    return released.future;
  }

  void open() {
    if (!released.isCompleted) released.complete();
  }
}

final class _Store extends InMemorySharedPreferencesStore {
  _Store() : super.empty();
  int writes = 0;
  @override
  Future<bool> setValue(String valueType, String key, Object value) {
    writes++;
    return super.setValue(valueType, key, value);
  }

  @override
  Future<bool> remove(String key) {
    writes++;
    return super.remove(key);
  }
}

final class _Engine extends NoopPlaybackEngine {
  final loaded = <PlaybackSource>[];
  int plays = 0;
  @override
  Future<void> load(
    PlaybackSource source, {
    Duration position = Duration.zero,
  }) async {
    loaded.add(source);
    await super.load(source, position: position);
  }

  @override
  Future<void> play() async {
    plays++;
    await super.play();
  }
}

final class _Downloads extends ChangeNotifier implements OfflineDownloads {
  int reads = 0;
  @override
  OfflineConnectionState get connectionState => OfflineConnectionState.ready;
  @override
  String? get errorMessage => null;
  @override
  List<OfflineDownload> get entries => const [];
  @override
  OfflineDownload? entryFor(MusicTrack track) => null;
  @override
  int? get storageQuotaBytes => null;
  @override
  int get storageCommittedBytes => 0;
  @override
  Future<PlaybackSource?> resolveLocalSource(MusicTrack track) async {
    reads++;
    return PlaybackSource(
      trackId: track.id,
      uri: Uri.file('/fixture/cached.flac'),
    );
  }

  @override
  Future<void> enqueue(MusicTrack track) async =>
      throw StateError('Unexpected mutation');
  @override
  Future<OfflineEnqueueBatchResult> enqueueBatch(
    Iterable<MusicTrack> tracks,
  ) async => throw StateError('Unexpected mutation');
  @override
  Future<void> pause(String id) async =>
      throw StateError('Unexpected mutation');
  @override
  Future<void> resume(String id) async =>
      throw StateError('Unexpected mutation');
  @override
  Future<void> cancel(String id) async =>
      throw StateError('Unexpected mutation');
  @override
  Future<void> retry(String id) async =>
      throw StateError('Unexpected mutation');
  @override
  Future<void> remove(String id) async =>
      throw StateError('Unexpected mutation');
  @override
  Future<void> setStorageQuotaBytes(int? value) async =>
      throw StateError('Unexpected mutation');
}

final class _Media implements SystemMediaSession {
  List<MusicTrack> queue = const [];
  int index = -1;
  MusicTrack? metadata;
  PlaybackState? state;
  int updates = 0;
  bool failMetadata = false;
  _Gate? metadataGate;
  @override
  void bindControls(SystemMediaControls controls) {}
  @override
  Future<void> updateQueueMetadata(
    List<MusicTrack> tracks,
    int currentIndex,
  ) async {
    updates++;
    queue = List.of(tracks);
    index = currentIndex;
  }

  @override
  Future<void> updateMetadata(MusicTrack? track) async {
    updates++;
    await metadataGate?.hold();
    if (failMetadata) throw StateError('Native publication unconfirmed');
    metadata = track;
  }

  @override
  Future<void> updatePlaybackState(
    PlaybackState value, {
    bool canGoNext = false,
    bool canGoPrevious = false,
  }) async {
    updates++;
    state = value;
  }

  @override
  Future<void> dispose() async {}
}

final class _Inbox implements AndroidAudioOpenConnection {
  final controller = StreamController<AndroidAudioOpenRequest>.broadcast(
    sync: true,
  );
  _Gate? initializationGate;
  int initializations = 0;
  int disposals = 0;
  int picks = 0;
  int refreshes = 0;
  final acknowledged = <String>[];
  @override
  Stream<AndroidAudioOpenRequest> get requests => controller.stream;
  @override
  Future<void> initialize() async {
    initializations++;
    await initializationGate?.hold();
  }

  @override
  Future<void> refresh() async => refreshes++;
  @override
  Future<void> acknowledge(String requestId) async =>
      acknowledged.add(requestId);
  @override
  Future<bool> pickAudioFiles() async {
    picks++;
    return false;
  }

  @override
  Future<void> dispose() async {
    disposals++;
    await controller.close();
  }
}

final class _Backend implements CrossfadeControl {
  final applied = <CrossfadeSettings>[];
  _Gate? gate;
  @override
  CrossfadeSettings crossfadeSettings = const CrossfadeSettings();
  @override
  CrossfadeCapability get crossfadeCapability =>
      const CrossfadeCapability(available: true);
  @override
  Duration get successorPreparationLeadTime => const Duration(seconds: 5);
  @override
  Stream<OutgoingPlaybackEnded> get outgoingPlaybackEnded =>
      const Stream.empty();
  @override
  Future<void> finishOutgoingPlayback() async {}
  @override
  Future<void> setCrossfadeSettings(CrossfadeSettings settings) async {
    await gate?.hold();
    applied.add(settings);
    crossfadeSettings = settings;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late SharedPreferencesStorePlatform previousStore;
  late _Store store;
  late AppPreferences preferences;
  late RuntimeGraphLifecycle lifecycle;
  late Open115Client client;
  late AuthSession account;
  late Open115Gateway gateway;
  late _Engine engine;
  late _Media media;
  late PlaybackCoordinator playback;
  final controllers = <AudioFileOpenController>[];
  final crossfades = <CrossfadeController>[];
  final libraries = <LibraryController>[];
  final inboxes = <_Inbox>[];
  final gates = <_Gate>[];
  var requests = 0;

  setUp(() async {
    previousStore = SharedPreferencesStorePlatform.instance;
    SharedPreferences.setMockInitialValues({});
    store = _Store();
    SharedPreferencesStorePlatform.instance = store;
    preferences = await AppPreferences.load();
    await preferences.setPlaybackMode('shuffle');
    lifecycle = RuntimeGraphLifecycle.preparing();
    requests = 0;
    client = Open115Client(
      httpClient: MockClient((_) async {
        requests++;
        throw StateError('Candidate must not request a source');
      }),
    );
    account = AuthSession(tokenStore: InMemoryTokenStore(), client: client);
    gateway = Open115Gateway(authSession: account, client: client);
    engine = _Engine();
    media = _Media();
    playback = PlaybackCoordinator(
      engine: engine,
      cloudGateway: gateway,
      preferences: preferences,
      mediaSession: media,
      lifecycle: lifecycle,
    );
  });

  tearDown(() async {
    for (final gate in gates) {
      gate.open();
    }
    for (final controller in controllers) {
      await controller.close();
    }
    for (final crossfade in crossfades) {
      await crossfade.close();
    }
    for (final library in libraries) {
      await library.close();
    }
    await playback.close();
    await engine.dispose();
    for (final inbox in inboxes) {
      if (inbox.disposals == 0) await inbox.dispose();
    }
    account.dispose();
    gateway.dispose();
    client.dispose();
    controllers.clear();
    crossfades.clear();
    libraries.clear();
    inboxes.clear();
    gates.clear();
    SharedPreferencesStorePlatform.instance = previousStore;
  });

  Future<void> prepare({PlaybackSessionSnapshot? snapshot}) async {
    await playback.hydratePreparedSession(
      snapshot: snapshot,
      tracks: [_first, _second],
    );
    lifecycle.markPrepared();
    lifecycle.beginActivation();
  }

  AudioFileOpenController audioFiles() {
    final library = LibraryController(
      authSession: account,
      lifecycle: lifecycle,
    );
    libraries.add(library);
    final controller = AudioFileOpenController(
      library: library,
      playback: playback,
      allowPlatformAudioOpen: false,
      lifecycle: lifecycle,
    );
    controllers.add(controller);
    return controller;
  }

  test('download dependency installation is activating-only, idempotent and dormant until explicit play', () async {
    final downloads = _Downloads();
    final other = _Downloads();
    addTearDown(downloads.dispose);
    addTearDown(other.dispose);
    expect(
      () => playback.installOfflineDownloadsForActivation(downloads),
      throwsStateError,
    );
    await prepare(snapshot: _snapshot());
    playback.installOfflineDownloadsForActivation(downloads);
    playback.installOfflineDownloadsForActivation(downloads);
    expect(
      () => playback.installOfflineDownloadsForActivation(other),
      throwsStateError,
    );
    await expectLater(playback.play(), throwsStateError);
    expect(downloads.reads, 0);
    expect(engine.loaded, isEmpty);
    expect(requests, 0);
    lifecycle.activate();
    expect(
      () => playback.installOfflineDownloadsForActivation(downloads),
      throwsStateError,
    );
    await playback.play();
    expect(downloads.reads, 1);
    expect(engine.loaded.single.uri, Uri.file('/fixture/cached.flac'));
    expect(engine.loaded.single.trackId, _first.id);
    expect(engine.plays, 1);
    expect(requests, 0);
  });

  test('activation catalog refresh preserves duplicate selection, shuffle and progress and publishes strictly without writes', () async {
    final snapshot = _snapshot();
    await prepare(snapshot: snapshot);
    final before = store.writes;
    final updated = _first.copyWith(
      title: 'Refreshed title',
      duration: const Duration(minutes: 5),
    );
    final unresolved = _second.copyWith(sourceType: MusicSourceType.unresolved);
    playback.refreshPreparedCatalogForActivation([updated, unresolved]);
    playback.refreshPreparedCatalogForActivation([updated, unresolved]);
    expect(playback.queue.map((track) => track.id), snapshot.queueIds);
    expect(playback.queueIndex, 2);
    expect(playback.currentTrack!.title, 'Refreshed title');
    expect(playback.queue[1].needsRelink, isTrue);
    expect(playback.position, snapshot.position);
    expect(playback.duration, const Duration(minutes: 5));
    expect(media.updates, 0);
    expect(store.writes, before);
    await playback.publishActivationSnapshot();
    expect(media.queue.map((track) => track.id), snapshot.queueIds);
    expect(media.index, 2);
    expect(media.metadata!.title, 'Refreshed title');
    expect(media.state!.status, PlaybackStatus.paused);
    expect(media.state!.position, snapshot.position);
    expect(store.writes, before);
    expect(engine.loaded, isEmpty);
    expect(engine.plays, 0);
    expect(requests, 0);
    lifecycle.activate();
    await playback.flushSession(requireConfirmation: true);
    expect(preferences.playbackSession!.encode(), snapshot.encode());
    expect(
      () => playback.refreshPreparedCatalogForActivation([updated, unresolved]),
      throwsStateError,
    );
    await expectLater(playback.publishActivationSnapshot(), throwsStateError);
  });

  test('missing or duplicate catalog rows fail before mutating any queue occurrence', () async {
    await prepare(snapshot: _snapshot());
    expect(
      () => playback.refreshPreparedCatalogForActivation([_first]),
      throwsStateError,
    );
    expect(
      () => playback.refreshPreparedCatalogForActivation([
        _first,
        _first,
        _second,
      ]),
      throwsStateError,
    );
    expect(playback.queue.map((track) => track.title), [
      'Old title',
      'Second',
      'Old title',
    ]);
    expect(playback.queueIndex, 2);
    expect(playback.position, _snapshot().position);
    expect(media.updates, 0);
    expect(engine.loaded, isEmpty);
  });

  test('activation snapshot publication reports failure and explicitly retries the current paused snapshot', () async {
    await prepare(snapshot: _snapshot());
    final before = store.writes;
    media.failMetadata = true;
    await expectLater(playback.publishActivationSnapshot(), throwsStateError);
    expect(media.state, isNull);
    media.failMetadata = false;
    await playback.publishActivationSnapshot();
    expect(media.metadata!.id, _first.id);
    expect(media.state!.status, PlaybackStatus.paused);
    expect(media.state!.position, _snapshot().position);
    expect(store.writes, before);
    expect(engine.loaded, isEmpty);
  });

  test('empty activation publishes idle and snapshot close waits an accepted native publication', () async {
    await prepare();
    final gate = _Gate();
    gates.add(gate);
    media.metadataGate = gate;
    final publishing = playback.publishActivationSnapshot();
    await gate.entered.future;
    var closed = false;
    final closing = playback.close().then((_) => closed = true);
    await Future<void>.delayed(Duration.zero);
    expect(closed, isFalse);
    gate.open();
    // Close revoked the candidate while its publication was waiting. It must
    // fail instead of claiming that a retired snapshot was fully published.
    await expectLater(publishing, throwsStateError);
    await closing;
    expect(engine.loaded, isEmpty);
    expect(requests, 0);
  });

  test(
    'idle activation publication clears queue metadata without opening audio',
    () async {
      await prepare();
      await playback.publishActivationSnapshot();
      expect(media.queue, isEmpty);
      expect(media.index, -1);
      expect(media.metadata, isNull);
      expect(media.state!.status, PlaybackStatus.idle);
      expect(engine.loaded, isEmpty);
    },
  );

  test('installed audio inbox stays dormant and is released when an activation candidate is abandoned', () async {
    final files = audioFiles();
    final inbox = _Inbox();
    final other = _Inbox();
    inboxes.addAll([inbox, other]);
    expect(
      () => files.installAndroidOpenForActivation(inbox),
      throwsStateError,
    );
    await expectLater(files.initialize(), throwsStateError);
    await prepare();
    files.installAndroidOpenForActivation(inbox);
    files.installAndroidOpenForActivation(inbox);
    expect(
      () => files.installAndroidOpenForActivation(other),
      throwsStateError,
    );
    await expectLater(files.initialize(), throwsStateError);
    await expectLater(files.pickAndOpen(), throwsStateError);
    await expectLater(
      files.openPaths(['/fixture/unopened.flac']),
      throwsStateError,
    );
    expect(inbox.initializations, 0);
    expect(inbox.controller.hasListener, isFalse);
    expect(inbox.acknowledged, isEmpty);
    expect(inbox.picks, 0);
    await files.close();
    expect(inbox.disposals, 1);
    expect(other.disposals, 0);
    expect(
      () => files.installAndroidOpenForActivation(inbox),
      throwsStateError,
    );
  });

  test('audio inbox initialization after activation is retained through close and cannot be replaced', () async {
    final files = audioFiles();
    final inbox = _Inbox();
    inboxes.add(inbox);
    final gate = _Gate();
    gates.add(gate);
    inbox.initializationGate = gate;
    await prepare();
    files.installAndroidOpenForActivation(inbox);
    lifecycle.activate();
    expect(
      () => files.installAndroidOpenForActivation(inbox),
      throwsStateError,
    );
    final initializing = files.initialize();
    await gate.entered.future;
    expect(inbox.controller.hasListener, isTrue);
    var closed = false;
    final closing = files.close().then((_) => closed = true);
    await Future<void>.delayed(Duration.zero);
    expect(closed, isFalse);
    expect(inbox.disposals, 0);
    gate.open();
    await initializing;
    await closing;
    expect(inbox.initializations, 1);
    expect(inbox.disposals, 1);
    expect(inbox.controller.hasListener, isFalse);
  });

  test('crossfade prepares the backend directly then routes active edits through its installed coordinator handoff', () async {
    final backend = _Backend();
    final saves = <CrossfadeSettings>[];
    const initial = CrossfadeSettings(
      enabled: true,
      duration: Duration(seconds: 7),
    );
    final controller = CrossfadeController(
      backend: backend,
      initialSettings: initial,
      saveSettings: (value) async => saves.add(value),
      lifecycle: lifecycle,
    );
    crossfades.add(controller);
    var applies = 0;
    var admissions = 0;
    Future<void> apply(CrossfadeSettings value) async {
      applies++;
      await backend.setCrossfadeSettings(value);
    }

    Future<void> admit(
      Future<void> Function(Future<void> Function(CrossfadeSettings) apply)
      operation,
    ) {
      admissions++;
      return operation(apply);
    }

    expect(
      () => controller.installOperationHandlersForActivation(
        applySettings: apply,
        acceptOperation: admit,
      ),
      throwsStateError,
    );
    await controller.initialize();
    expect(backend.applied, [initial]);
    expect(saves, isEmpty);
    await expectLater(
      controller.update(const CrossfadeSettings()),
      throwsStateError,
    );
    await prepare();
    controller.installOperationHandlersForActivation(
      applySettings: apply,
      acceptOperation: admit,
    );
    controller.installOperationHandlersForActivation(
      applySettings: apply,
      acceptOperation: admit,
    );
    expect(
      () => controller.installOperationHandlersForActivation(
        applySettings: (_) async {},
        acceptOperation: admit,
      ),
      throwsStateError,
    );
    await expectLater(controller.retry(), throwsStateError);
    lifecycle.activate();
    const changed = CrossfadeSettings(
      enabled: true,
      duration: Duration(seconds: 3),
    );
    await controller.update(changed);
    expect(applies, 1);
    expect(admissions, 1);
    expect(backend.applied, [initial, changed]);
    expect(saves, [changed]);
    expect(controller.settings, changed);
    expect(
      () => controller.installOperationHandlersForActivation(
        applySettings: apply,
        acceptOperation: admit,
      ),
      throwsStateError,
    );
  });

  test('preparation never calls prewired ordinary crossfade handlers and installation cannot overtake backend initialization', () async {
    final backend = _Backend();
    final gate = _Gate();
    gates.add(gate);
    backend.gate = gate;
    final controller = CrossfadeController(
      backend: backend,
      applySettings: (_) async => throw StateError('ordinary apply used'),
      acceptOperation: (_) async => throw StateError('ordinary admission used'),
      lifecycle: lifecycle,
    );
    crossfades.add(controller);
    final initializing = controller.initialize();
    await gate.entered.future;
    await prepare();
    expect(
      () => controller.installOperationHandlersForActivation(
        applySettings: (_) async {},
        acceptOperation: (_) async {},
      ),
      throwsStateError,
    );
    gate.open();
    await initializing;
    expect(backend.applied, [const CrossfadeSettings()]);
    expect(controller.errorMessage, isNull);
    await controller.close();
    expect(
      () => controller.installOperationHandlersForActivation(
        applySettings: (_) async {},
        acceptOperation: (_) async {},
      ),
      throwsStateError,
    );
  });
}
