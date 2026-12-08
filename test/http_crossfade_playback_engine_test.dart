import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart';
import 'package:tuneberth/features/playback/data/crossfade_playback_engine.dart';
import 'package:tuneberth/features/playback/data/media_kit_playback_engine.dart';
import 'package:tuneberth/features/playback/data/mpv_successor_event_client.dart';
import 'package:tuneberth/features/playback/data/playback_http_source_bridge.dart';
import 'package:tuneberth/features/playback/domain/crossfade_control.dart';
import 'package:tuneberth/features/playback/domain/playback_engine.dart';
import 'package:tuneberth/features/playback/domain/playback_source.dart';
import 'package:tuneberth/features/playback/domain/playback_transition.dart';

// Real per-deck HTTP bridges and real MediaKitPlaybackEngine adapters, with a
// deterministic native host. These tests verify transport/state ownership;
// the native common-output PCM probe separately proves audible overlap.
final class _Events
    implements NativeSuccessorEventClient, NativePrefetchControl {
  final stream = StreamController<NativePlaybackEvent>.broadcast(sync: true);
  final ids = <int>[];
  final admissions = <bool>[];
  int? active;
  int nextId = 1;
  bool paused = true;
  bool closed = false;

  @override
  Stream<NativePlaybackEvent> get events => stream.stream;
  @override
  int? get playingEntryId => active;
  @override
  List<int> readPlaylistEntryIds() => List.of(ids);
  @override
  void drain() {}
  @override
  void setPrefetchEnabled(bool value) {}
  @override
  void continueLoad(int id, {required bool allowed}) => admissions.add(allowed);
  @override
  void setPaused(bool value) {
    paused = value;
    if (active != null) property('pause', value);
  }

  void property(String name, Object value) {
    if (!closed && active != null) {
      stream.add(
        NativePlaybackEvent(
          NativePlaybackEventKind.property,
          entryId: active!,
          property: name,
          value: value,
        ),
      );
    }
  }

  void opened() {
    ids
      ..clear()
      ..add(nextId++);
    active = ids.single;
    stream.add(
      NativePlaybackEvent(NativePlaybackEventKind.started, entryId: active!),
    );
    stream.add(
      NativePlaybackEvent(
        NativePlaybackEventKind.loadGate,
        entryId: active!,
        hookId: active!,
      ),
    );
    if (!admissions.last) return;
    stream.add(
      NativePlaybackEvent(NativePlaybackEventKind.loaded, entryId: active!),
    );
    property('pause', paused);
    property('paused-for-cache', false);
    property('duration', 12.0);
  }

  @override
  Future<void> close() async {
    if (closed) return;
    closed = true;
    await stream.close();
  }
}

final class _Streams implements PlayerStream {
  @override
  Stream<Duration> get position => const Stream.empty();
  @override
  Stream<bool> get completed => const Stream.empty();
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
  _Host(this.events);
  final _Events events;
  final media = <Media>[];
  final properties = <String, String>{
    'volume': '70',
    'speed': '1',
    'audio-pitch-correction': 'yes',
    'audio-device': 'auto',
    'af': '',
    'pause': 'yes',
  };
  @override
  bool disposed = false;
  @override
  PlayerConfiguration get configuration => const PlayerConfiguration();
  @override
  PlayerStream get stream => _Streams();
  @override
  Future<void> open(
    Playable value, {
    bool play = true,
    bool synchronized = true,
  }) async {
    media.add(value as Media);
    events.paused = !play;
    events.opened();
  }

  @override
  Future<void> setPlaylistMode(
    PlaylistMode mode, {
    bool synchronized = true,
  }) async {
    expect(mode, PlaylistMode.none);
  }

  @override
  Future<void> setVolume(double value, {bool synchronized = true}) async =>
      properties['volume'] = '$value';
  @override
  Future<void> setRate(double value, {bool synchronized = true}) async =>
      properties['speed'] = '$value';
  @override
  Future<String> getProperty(
    String property, {
    bool waitForInitialization = true,
  }) async => properties[property] ?? 'no';
  @override
  Future<void> setProperty(
    String property,
    String value, {
    bool waitForInitialization = true,
  }) async => properties[property] = value;
  @override
  Future<void> play({bool synchronized = true}) async =>
      events.setPaused(false);
  @override
  Future<void> pause({bool synchronized = true}) async =>
      events.setPaused(true);
  @override
  Future<void> stop({
    bool synchronized = true,
    bool open = false,
    bool notify = true,
  }) async {
    events.setPaused(true);
  }

  @override
  Future<void> seek(Duration position, {bool synchronized = true}) async =>
      events.property('time-pos', position.inMicroseconds / 1000000);
  @override
  Future<void> dispose({bool synchronized = true}) async => disposed = true;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _Fixture {
  late HttpServer origin;
  final reader = HttpClient();
  final headers = <String>[];
  final hosts = <_Host>[];
  final events = <_Events>[];
  final decks = <MediaKitPlaybackEngine>[];
  final states = <PlaybackState>[];
  late CrossfadePlaybackEngine engine;
  Duration elapsed = Duration.zero;
  int epoch = 0;
  int refreshes = 0;
  bool rejectStale = false;

  PlaybackSource source(String id, String header) => PlaybackSource(
    trackId: id,
    uri: Uri.http('127.0.0.1:${origin.port}', '/same-audio'),
    headers: {'Authorization': header, 'User-Agent': 'agent-$header'},
  );

  MediaKitPlaybackEngine createDeck() {
    final event = _Events();
    final host = _Host(event);
    final deck = MediaKitPlaybackEngine(
      player: Player(platformPlayer: host),
      successorClient: event,
      httpSourceBridge: PlaybackHttpSourceBridge(),
      httpSessionEpoch: () => epoch,
      resolveHttpSource: (old, force) async {
        expect(force, isTrue);
        refreshes++;
        return source(old.trackId, 'fresh-${old.trackId}');
      },
    );
    events.add(event);
    hosts.add(host);
    decks.add(deck);
    return deck;
  }

  Future<void> start() async {
    origin = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    origin.listen((request) async {
      final header = request.headers.value('authorization') ?? 'missing';
      headers.add(header);
      expect(request.headers.value('user-agent'), 'agent-$header');
      if (rejectStale && header == 'stale-b') {
        request.response.statusCode = 403;
      } else {
        request.response.headers.contentType = ContentType('audio', 'wav');
        request.response.add(header.codeUnits);
      }
      await request.response.close();
    });
    engine = CrossfadePlaybackEngine(
      primary: createDeck(),
      createStandby: createDeck,
      configureDeck: (_) async {},
      runWhenSettingsConfirmed: (action) => action(),
      settings: const CrossfadeSettings(enabled: true),
      outputCapability: const CrossfadeCapability(
        available: true,
        supportsHttpSources: true,
      ),
      elapsed: () => elapsed,
      automaticTick: false,
    );
    engine.states.listen(states.add);
    await engine.load(source('a', 'a'));
    await engine.play();
  }

  SuccessorPlan plan({String header = 'b', bool local = false}) =>
      SuccessorPlan(
        planToken: Object(),
        fromOccurrence: engine.currentOccurrence!,
        toOccurrence: PlaybackOccurrence(trackId: 'b'),
        source: local
            ? PlaybackSource(trackId: 'b', uri: Uri.file('/test/b.wav'))
            : source('b', header),
        strategy: SuccessorTransitionStrategy.crossfade,
        crossfadeDuration: const Duration(seconds: 4),
      );

  Future<({int status, String body})> fetch(Media value) async {
    final response = await (await reader.getUrl(Uri.parse(value.uri))).close();
    final bytes = await response.fold<List<int>>(
      [],
      (all, next) => all..addAll(next),
    );
    return (status: response.statusCode, body: String.fromCharCodes(bytes));
  }

  Future<void> commit() async {
    events.first.property('time-pos', 8.0);
    await Future<void>.delayed(Duration.zero);
    await engine.pump();
  }

  Future<void> expectRevoked(Media value) async {
    try {
      expect((await fetch(value)).status, 410);
    } on SocketException {
      // A retired deck owns its own server; disposal removes that endpoint.
    } on HttpException {
      // Revocation may close a request accepted just before server retirement.
    } on OSError catch (error) {
      expect(error.errorCode, anyOf(54, 61, 104, 111, 10054, 10061));
    }
  }

  Future<void> close() async {
    reader.close(force: true);
    await engine.dispose();
    await origin.close(force: true);
  }
}

void main() {
  late _Fixture f;
  setUp(() async {
    f = _Fixture();
    await f.start();
  });
  tearDown(() => f.close());

  test(
    'two HTTP decks keep same-URI headers isolated through the committed tail',
    () async {
      final plan = f.plan();
      final prepared = await f.engine.prepareNext(plan);
      expect(prepared.level, SuccessorPreparationLevel.nativeQueued);
      expect(f.hosts, hasLength(2));
      final a = f.hosts[0].media.single;
      final b = f.hosts[1].media.single;
      expect(a.uri, isNot(b.uri));
      expect(a.httpHeaders?.isEmpty ?? true, isTrue);
      expect(b.httpHeaders?.isEmpty ?? true, isTrue);
      expect(f.headers, isEmpty);
      expect(await f.fetch(a), (status: 200, body: 'a'));
      expect(await f.fetch(b), (status: 200, body: 'b'));
      await f.commit();
      expect(f.engine.currentOccurrence, same(plan.toOccurrence));
      expect(await f.fetch(a), (status: 200, body: 'a'));
      f.elapsed += const Duration(seconds: 4);
      await f.engine.pump();
      expect(f.hosts.first.disposed, isTrue);
      await f.expectRevoked(a);
      expect(await f.fetch(b), (status: 200, body: 'b'));
      expect(f.engine.currentOccurrence, same(plan.toOccurrence));
    },
  );

  test('standby HTTP expiry recovery refreshes only its own lease', () async {
    f.rejectStale = true;
    await f.engine.prepareNext(f.plan(header: 'stale-b'));
    expect(await f.fetch(f.hosts[1].media.single), (
      status: 200,
      body: 'fresh-b',
    ));
    expect(await f.fetch(f.hosts[0].media.single), (status: 200, body: 'a'));
    expect(f.headers, ['stale-b', 'fresh-b', 'a']);
    expect(f.refreshes, 1);
    expect(f.engine.currentOccurrence!.trackId, 'a');
  });

  test('candidate cancellation revokes B while retaining A playback and credentials', () async {
    final plan = f.plan();
    await f.engine.prepareNext(plan);
    final incoming = f.hosts[1].media.single;
    await f.engine.cancelPreparedNext(plan.planToken);
    await f.expectRevoked(incoming);
    expect(await f.fetch(f.hosts[0].media.single), (status: 200, body: 'a'));
    expect(f.events.first.paused, isFalse);
    expect(f.engine.currentOccurrence, same(plan.fromOccurrence));
  });

  test('account revocation invalidates both committed HTTP owners without reviving A', () async {
    final plan = f.plan();
    await f.engine.prepareNext(plan);
    final a = f.hosts[0].media.single;
    final b = f.hosts[1].media.single;
    await f.commit();
    f.epoch++;
    final revoke = [for (final deck in f.decks) deck.invalidateHttpSources()];
    await Future.wait(revoke);
    await f.engine.pump();
    await f.expectRevoked(a);
    await f.expectRevoked(b);
    expect(f.headers, isEmpty);
    expect(f.engine.currentOccurrence, same(plan.toOccurrence));
    expect(f.states.last.status, PlaybackStatus.error);
    await expectLater(f.engine.play(), throwsStateError);
  });

  test(
    'revoking a cloud tail preserves a confirmed local incoming source',
    () async {
      final plan = f.plan(local: true);
      final tails = <OutgoingPlaybackEnded>[];
      f.engine.outgoingPlaybackEnded.listen(tails.add);
      await f.engine.prepareNext(plan);
      final a = f.hosts[0].media.single;
      expect(await f.fetch(a), (status: 200, body: 'a'));
      await f.commit();
      f.epoch++;
      await f.decks.first.invalidateHttpSources();
      await f.engine.pump();
      await f.expectRevoked(a);
      expect(f.engine.currentOccurrence, same(plan.toOccurrence));
      expect(f.states.last.status, PlaybackStatus.playing);
      expect(tails.single.occurrence, same(plan.fromOccurrence));
      expect(tails.single.completed, isFalse);
      expect(f.events.last.paused, isFalse);
    },
  );
}
