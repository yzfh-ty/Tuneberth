import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/features/playback/data/playback_http_source_bridge.dart';
import 'package:media_kit/media_kit.dart';
import 'package:tuneberth/features/playback/data/media_kit_playback_engine.dart';
import 'package:tuneberth/features/playback/data/mpv_successor_event_client.dart';
import 'package:tuneberth/features/playback/domain/playback_engine.dart';
import 'package:tuneberth/features/playback/domain/playback_source.dart';
import 'package:tuneberth/features/playback/domain/playback_transition.dart';

final class _Client
    implements NativeSuccessorEventClient, NativePrefetchControl {
  final controller = StreamController<NativePlaybackEvent>.broadcast(
    sync: true,
  );
  final ids = <int>[];
  final gates = <bool>[];
  int? currentId;
  bool paused = true;
  bool closed = false;
  bool failLoadAdmission = false;
  Future<void>? closing;
  int nextId = 1;
  bool prefetchEnabled = true;
  bool failPrefetch = false;
  final prefetchChanges = <bool>[];

  @override
  void setPrefetchEnabled(bool enabled) {
    prefetchChanges.add(enabled);
    if (failPrefetch) throw StateError('Prefetch option not confirmed');
    prefetchEnabled = enabled;
  }

  @override
  Stream<NativePlaybackEvent> get events => controller.stream;
  @override
  int? get playingEntryId => currentId;
  @override
  List<int> readPlaylistEntryIds() => List.of(ids);
  @override
  void drain() {}
  @override
  void setPaused(bool value) {
    paused = value;
    if (currentId != null) property(currentId!, 'pause', value);
  }

  @override
  void continueLoad(int hookId, {required bool allowed}) {
    if (failLoadAdmission) throw StateError('Native hook unavailable');
    gates.add(allowed);
    if (!allowed) {
      paused = true;
      ids.clear();
      currentId = null;
    }
  }

  @override
  Future<void> close() {
    closed = true;
    return closing ??= Future<void>.microtask(() => controller.close());
  }

  void property(int id, String name, Object value) => controller.add(
    NativePlaybackEvent(
      NativePlaybackEventKind.property,
      entryId: id,
      property: name,
      value: value,
    ),
  );

  void activate(int id) {
    currentId = id;
    controller.add(
      NativePlaybackEvent(NativePlaybackEventKind.started, entryId: id),
    );
    controller.add(
      NativePlaybackEvent(
        NativePlaybackEventKind.loadGate,
        entryId: id,
        hookId: id,
      ),
    );
    if (!gates.last) return;
    controller.add(
      NativePlaybackEvent(NativePlaybackEventKind.loaded, entryId: id),
    );
    property(id, 'pause', paused);
    property(id, 'paused-for-cache', false);
    property(id, 'duration', 12.0);
  }

  void eof(int id) => controller.add(
    NativePlaybackEvent(NativePlaybackEventKind.ended, entryId: id, reason: 0),
  );
}

final class _Streams implements PlayerStream {
  final positions = StreamController<Duration>.broadcast(sync: true);
  final completions = StreamController<bool>.broadcast(sync: true);
  @override
  Stream<Duration> get position => positions.stream;
  @override
  Stream<bool> get completed => completions.stream;
  @override
  Stream<bool> get playing => const Stream.empty();
  @override
  Stream<bool> get buffering => const Stream.empty();
  @override
  Stream<Duration> get duration => const Stream.empty();
  @override
  Stream<String> get error => const Stream.empty();
  @override
  Stream<PlayerLog> get log => const Stream.empty();
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _Host implements NativePlayer {
  _Host(this.client);
  final _Client client;
  final streams = _Streams();
  final calls = <String>[];
  final media = <Media>[];
  Future<void> Function()? beforeAppend;
  Future<void> Function()? afterAppend;
  Future<void> Function()? beforeRemove;
  bool ignoreRemove = false;
  bool activateOnAppend = false;
  bool startBeforeAppendVisible = false;
  double rate = 1;

  @override
  PlayerConfiguration get configuration => const PlayerConfiguration();
  @override
  PlayerStream get stream => streams;
  @override
  Future<void> open(
    Playable playable, {
    bool play = true,
    bool synchronized = true,
  }) async {
    calls.add('open');
    media.add(playable as Media);
    client.ids
      ..clear()
      ..add(client.nextId++);
    client.paused = !play;
    if (!client.closed) client.activate(client.ids.single);
  }

  @override
  Future<void> add(Media item, {bool synchronized = true}) async {
    calls.add('add');
    media.add(item);
    await beforeAppend?.call();
    final id = client.nextId++;
    if (startBeforeAppendVisible) {
      client.controller.add(
        NativePlaybackEvent(NativePlaybackEventKind.started, entryId: id),
      );
    }
    client.ids.add(id);
    if (activateOnAppend) client.activate(id);
    await afterAppend?.call();
  }

  @override
  Future<void> remove(int index, {bool synchronized = true}) async {
    calls.add('remove');
    await beforeRemove?.call();
    if (!ignoreRemove) client.ids.removeAt(index);
  }

  @override
  Future<void> setPlaylistMode(
    PlaylistMode mode, {
    bool synchronized = true,
  }) async {
    expect(mode, PlaylistMode.none);
  }

  @override
  Future<void> setRate(double value, {bool synchronized = true}) async =>
      rate = value;
  @override
  Future<void> setProperty(
    String property,
    String value, {
    bool waitForInitialization = true,
  }) async {}
  @override
  Future<String> getProperty(
    String property, {
    bool waitForInitialization = true,
  }) async => property == 'speed' ? '$rate' : 'yes';
  @override
  Future<void> setVolume(double volume, {bool synchronized = true}) async {}
  @override
  Future<void> pause({bool synchronized = true}) async =>
      client.setPaused(true);
  @override
  Future<void> stop({
    bool synchronized = true,
    bool open = false,
    bool notify = true,
  }) async {
    calls.add('stop');
    client.ids.clear();
    client.currentId = null;
  }

  @override
  Future<void> seek(Duration position, {bool synchronized = true}) async {}
  @override
  Future<void> dispose({bool synchronized = true}) async {
    await streams.positions.close();
    await streams.completions.close();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late HttpServer origin;
  late HttpClient reader;
  late _Client client;
  late _Host host;
  late MediaKitPlaybackEngine engine;
  late List<String> credentials;
  late int epoch;
  late int refreshes;
  late bool rejectStale;

  PlaybackSource source(String id, String credential) => PlaybackSource(
    trackId: id,
    uri: Uri.http('127.0.0.1:${origin.port}', '/same-audio'),
    headers: {'Authorization': credential, 'User-Agent': 'agent-$credential'},
  );
  Future<({int status, List<int> bytes})> fetch(Media media) async {
    final request = await reader.getUrl(Uri.parse(media.uri));
    final response = await request.close();
    final bytes = await response.fold(
      <int>[],
      (List<int> all, List<int> next) => all..addAll(next),
    );
    return (status: response.statusCode, bytes: bytes);
  }

  SuccessorPlan plan(String id, String credential) => SuccessorPlan(
    planToken: Object(),
    fromOccurrence: engine.currentOccurrence!,
    toOccurrence: PlaybackOccurrence(trackId: id),
    source: source(id, credential),
  );

  setUp(() async {
    credentials = [];
    epoch = 0;
    refreshes = 0;
    rejectStale = false;
    origin = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    origin.listen((request) async {
      final credential = request.headers.value('Authorization') ?? 'missing';
      credentials.add(credential);
      expect(request.headers.value('User-Agent'), 'agent-$credential');
      if (rejectStale && credential == 'stale-b') {
        request.response.statusCode = 403;
      } else {
        request.response.headers.contentType = ContentType('audio', 'wav');
        request.response.add(credential.codeUnits);
      }
      await request.response.close();
    });
    reader = HttpClient();
    client = _Client();
    host = _Host(client);
    engine = MediaKitPlaybackEngine(
      player: Player(platformPlayer: host),
      successorClient: client,
      httpSourceBridge: PlaybackHttpSourceBridge(),
      httpSessionEpoch: () => epoch,
      resolveHttpSource: (old, forceRefresh) async {
        expect(forceRefresh, isTrue);
        refreshes++;
        return source(old.trackId, 'fresh-b');
      },
    );
    addTearDown(() async {
      reader.close(force: true);
      await engine.dispose();
      await origin.close(force: true);
    });
    await engine.load(source('a', 'a'));
    await engine.play();
  });

  test(
    'native same-URI occurrences receive separate transports and credentials',
    () async {
      final next = plan('b', 'b');
      await engine.prepareNext(next);
      expect(host.media, hasLength(2));
      expect(host.media[0].uri, isNot(host.media[1].uri));
      expect(
        host.media.every((media) => media.httpHeaders?.isEmpty ?? false),
        isTrue,
      );
      expect(credentials, isEmpty);
      expect((await fetch(host.media[0])).bytes, 'a'.codeUnits);
      expect((await fetch(host.media[1])).bytes, 'b'.codeUnits);
      expect(credentials, ['a', 'b']);
      expect(engine.currentOccurrence!.trackId, 'a');
    },
  );

  test('candidate 403 refresh changes only its own bound headers', () async {
    rejectStale = true;
    await engine.prepareNext(plan('b', 'stale-b'));
    expect((await fetch(host.media[1])).bytes, 'fresh-b'.codeUnits);
    expect((await fetch(host.media[0])).bytes, 'a'.codeUnits);
    expect(credentials, ['stale-b', 'fresh-b', 'a']);
    expect(refreshes, 1);
  });

  test(
    'candidate cancellation revokes its URI without touching current source',
    () async {
      final next = plan('b', 'b');
      await engine.prepareNext(next);
      await engine.cancelPreparedNext(next.planToken);
      expect((await fetch(host.media[1])).status, 410);
      expect((await fetch(host.media[0])).bytes, 'a'.codeUnits);
      expect(credentials, ['a']);
      expect(client.paused, isFalse);
    },
  );

  test(
    'identity commit retires outgoing transport and preserves incoming',
    () async {
      final next = plan('b', 'b');
      await engine.prepareNext(next);
      client.activate(client.ids.last);
      await Future<void>.delayed(Duration.zero);
      expect(engine.currentOccurrence, same(next.toOccurrence));
      expect((await fetch(host.media[0])).status, 410);
      expect((await fetch(host.media[1])).bytes, 'b'.codeUnits);
    },
  );

  test(
    'session invalidation revokes active and candidate before upstream IO',
    () async {
      final states = <PlaybackState>[];
      final subscription = engine.states.listen(states.add);
      addTearDown(subscription.cancel);
      await engine.prepareNext(plan('b', 'b'));
      final originalId = client.ids.first;
      epoch++;
      await engine.invalidateHttpSources();
      expect((await fetch(host.media[0])).status, 410);
      expect((await fetch(host.media[1])).status, 410);
      expect(credentials, isEmpty);
      expect(client.paused, isTrue);
      client.property(originalId, 'pause', false);
      client.eof(originalId);
      await Future<void>.delayed(Duration.zero);
      expect(states.last.status, PlaybackStatus.error);
      expect(states.last.errorMessage, contains('账号状态已改变'));
      await expectLater(engine.play(), throwsStateError);
      await engine.load(source('new', 'new'));
      expect((await fetch(host.media.last)).bytes, 'new'.codeUnits);
    },
  );

  test(
    'cancel during pending native append synchronously revokes candidate',
    () async {
      final entered = Completer<void>();
      final gate = Completer<void>();
      host.beforeAppend = () {
        entered.complete();
        return gate.future;
      };
      final next = plan('b', 'b');
      final preparing = engine.prepareNext(next);
      final rejected = expectLater(preparing, throwsStateError);
      await entered.future;
      final cancelling = engine.cancelPreparedNext();
      expect((await fetch(host.media[1])).status, 410);
      expect(credentials, isEmpty);
      gate.complete();
      await rejected;
      await cancelling;
      expect(client.ids, hasLength(1));
      expect((await fetch(host.media[0])).bytes, 'a'.codeUnits);
    },
  );

  test('source replacement and stop revoke every old URI', () async {
    await engine.prepareNext(plan('b', 'b'));
    await engine.load(source('c', 'c'));
    expect((await fetch(host.media[0])).status, 410);
    expect((await fetch(host.media[1])).status, 410);
    expect((await fetch(host.media[2])).bytes, 'c'.codeUnits);
    await engine.stop();
    expect((await fetch(host.media[2])).status, 410);
  });

  test('dispose closes occurrence transport and its listening port', () async {
    final uri = Uri.parse(host.media.single.uri);
    await expectLater(
      ServerSocket.bind(
        InternetAddress.loopbackIPv4,
        uri.port,
        shared: false,
      ).timeout(const Duration(seconds: 2)),
      throwsA(isA<SocketException>()),
    );
    await engine.dispose().timeout(const Duration(seconds: 2));
    // A second exclusive listener is rejected while the engine owns the
    // endpoint, and succeeds only after native/HTTP disposal released it.
    final replacement = await ServerSocket.bind(
      InternetAddress.loopbackIPv4,
      uri.port,
      shared: false,
    ).timeout(const Duration(seconds: 2));
    try {
      expect(replacement.port, uri.port);
    } finally {
      await replacement.close();
    }
  });
}
