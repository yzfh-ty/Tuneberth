import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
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
  bool completeDuringResume = false;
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
    if (!value && completeDuringResume && currentId != null) {
      eof(currentId!);
      throw StateError('Pause readback after rapid EOF');
    }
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
  Future<void> Function()? beforeAppend;
  Future<void> Function()? afterAppend;
  Future<void> Function()? beforeOpen;
  Future<void> Function()? afterOpen;
  bool activateOnOpen = true;
  Future<void> Function()? beforeRemove;
  bool ignoreRemove = false;
  bool failDispose = false;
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
    await beforeOpen?.call();
    client.ids
      ..clear()
      ..add(client.nextId++);
    client.paused = !play;
    if (!client.closed && activateOnOpen) client.activate(client.ids.single);
    await afterOpen?.call();
  }

  @override
  Future<void> add(Media media, {bool synchronized = true}) async {
    calls.add('add');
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
  Future<void> play({bool synchronized = true}) async =>
      client.setPaused(false);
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
    if (failDispose) throw StateError('Native destruction unconfirmed');
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

PlaybackSource _source(String id, {String? path}) => PlaybackSource(
  trackId: id,
  uri: Uri.file(
    path ?? (Platform.isWindows ? 'C:/music/$id.wav' : '/music/$id.wav'),
  ),
);

void main() {
  late _Client client;
  late _Host host;
  late MediaKitPlaybackEngine engine;
  late List<PlaybackState> states;
  late List<PlaybackTransition> transitions;
  late StreamSubscription<PlaybackState> stateSubscription;
  late StreamSubscription<PlaybackTransition> transitionSubscription;

  setUp(() async {
    client = _Client();
    host = _Host(client);
    engine = MediaKitPlaybackEngine(
      player: Player(platformPlayer: host),
      successorClient: client,
    );
    states = [];
    transitions = [];
    stateSubscription = engine.states.listen(states.add);
    transitionSubscription = engine.transitions.listen(transitions.add);
    addTearDown(() async {
      await stateSubscription.cancel();
      await transitionSubscription.cancel();
      await engine.dispose();
    });
    await engine.load(_source('a'));
    await engine.play();
    await Future<void>.delayed(Duration.zero);
    states.clear();
  });

  SuccessorPlan plan(String id, {String? path}) => SuccessorPlan(
    planToken: Object(),
    fromOccurrence: engine.currentOccurrence!,
    toOccurrence: PlaybackOccurrence(trackId: id),
    source: _source(id, path: path),
  );

  test(
    'native queue is explicit, bounded and never claims verified gapless',
    () async {
      expect(engine.successorCapability.nativeAvailable, isTrue);
      expect(engine.successorCapability.gaplessVerified, isFalse);
      final candidate = plan('b');
      final prepared = await engine.prepareNext(candidate);
      expect(prepared.level, SuccessorPreparationLevel.nativeQueued);
      expect(prepared.planToken, same(candidate.planToken));
      expect(client.ids, hasLength(2));
      expect(engine.currentOccurrence!.trackId, 'a');
      expect(transitions, isEmpty);
      expect(host.calls, ['open', 'add']);
    },
  );

  test(
    'native loaded identity commits before incoming states without reopen',
    () async {
      final candidate = plan('b');
      await engine.prepareNext(candidate);
      final order = <String>[];
      final identity = engine.transitions.listen(
        (event) => order.add('transition'),
      );
      final timeline = engine.states.listen((state) {
        if (state.trackId == 'b') order.add('state');
      });
      addTearDown(identity.cancel);
      addTearDown(timeline.cancel);
      final oldId = client.ids.first;
      final incomingId = client.ids.last;
      client.eof(oldId);
      client.activate(incomingId);
      await Future<void>.delayed(Duration.zero);
      expect(transitions, hasLength(1));
      expect(engine.currentOccurrence, same(candidate.toOccurrence));
      expect(order.first, 'transition');
      expect(
        states.where((state) => state.status == PlaybackStatus.completed),
        isEmpty,
      );
      expect(states.last.trackId, 'b');
      expect(states.last.status, PlaybackStatus.playing);
      expect(host.calls.where((call) => call == 'open'), hasLength(1));
      expect(client.ids, [incomingId]);
    },
  );

  test(
    'old source properties and EOF never acquire the incoming identity',
    () async {
      await engine.prepareNext(plan('b'));
      final oldId = client.ids.first;
      final incomingId = client.ids.last;
      client.activate(incomingId);
      client.property(oldId, 'time-pos', 999.0);
      client.property(oldId, 'eof-reached', true);
      client.eof(oldId);
      host.streams.positions.add(const Duration(seconds: 888));
      host.streams.completions.add(true);
      client.property(incomingId, 'time-pos', 0.125);
      await Future<void>.delayed(Duration.zero);
      expect(transitions, hasLength(1));
      expect(states.last.position, const Duration(milliseconds: 125));
      expect(states.where((state) => state.position.inSeconds > 12), isEmpty);
      expect(
        states.where((state) => state.status == PlaybackStatus.completed),
        isEmpty,
      );
    },
  );

  test(
    'native readback rejects an observation for a source already left',
    () async {
      await engine.prepareNext(plan('b'));
      final oldId = client.ids.first;
      client.currentId = client.ids.last;
      client.property(oldId, 'time-pos', 555.0);
      await Future<void>.delayed(Duration.zero);
      expect(states.where((state) => state.position.inSeconds == 555), isEmpty);
    },
  );

  test(
    'same file and track can recur with a distinct native occurrence',
    () async {
      final initial = engine.currentOccurrence!;
      final candidate = plan('a');
      await engine.prepareNext(candidate);
      client.activate(client.ids.last);
      await Future<void>.delayed(Duration.zero);
      expect(transitions.single.fromOccurrence, same(initial));
      expect(transitions.single.toOccurrence, same(candidate.toOccurrence));
      expect(
        identical(initial.token, engine.currentOccurrence!.token),
        isFalse,
      );
      expect(host.calls.where((call) => call == 'open'), hasLength(1));
    },
  );

  test(
    'cancellation removes queued next while leaving current audio alone',
    () async {
      final candidate = plan('b');
      await engine.prepareNext(candidate);
      final original = client.ids.first;
      await engine.cancelPreparedNext(candidate.planToken);
      expect(client.ids, [original]);
      expect(client.paused, isFalse);
      client.eof(original);
      await Future<void>.delayed(Duration.zero);
      expect(
        states.where((state) => state.status == PlaybackStatus.completed),
        hasLength(1),
      );
      expect(transitions, isEmpty);
    },
  );

  test(
    'queued same-track states retain outgoing occurrence after native commit',
    () async {
      final outgoing = engine.currentOccurrence!;
      final candidate = plan('a');
      await engine.prepareNext(candidate);
      final delivered = <({PlaybackState state, Object? currentToken})>[];
      final subscription = engine.states.listen((state) {
        delivered.add((
          state: state,
          currentToken: engine.currentOccurrence?.token,
        ));
      });
      addTearDown(subscription.cancel);
      final oldId = client.ids.first;
      // These states are enqueued, but cannot be delivered until this stack
      // yields. A synchronous repeat commit happens first with the same ID.
      client.property(oldId, 'time-pos', 11.0);
      client.property(oldId, 'pause', false);
      client.activate(client.ids.last);
      expect(engine.currentOccurrence, same(candidate.toOccurrence));
      expect(delivered, isEmpty);
      await Future<void>.delayed(Duration.zero);

      final old = delivered.where(
        (event) => identical(event.state.occurrenceToken, outgoing.token),
      );
      expect(old, isNotEmpty);
      expect(old.any((event) => event.state.position.inSeconds == 11), isTrue);
      expect(
        old.any((event) => event.state.status == PlaybackStatus.playing),
        isTrue,
      );
      expect(
        old.every(
          (event) =>
              identical(event.currentToken, candidate.toOccurrence.token),
        ),
        isTrue,
      );
      final incoming = delivered.where(
        (event) => identical(
          event.state.occurrenceToken,
          candidate.toOccurrence.token,
        ),
      );
      expect(incoming, isNotEmpty);
      expect(
        incoming.every((event) => event.state.position == Duration.zero),
        isTrue,
      );
      expect(
        old.first.state.copyWith(status: PlaybackStatus.paused).occurrenceToken,
        same(outgoing.token),
      );
    },
  );

  test('stop clears occurrence identity from the idle state', () async {
    final outgoing = engine.currentOccurrence!;
    client.property(client.ids.single, 'time-pos', 0.125);
    await engine.stop();
    await Future<void>.delayed(Duration.zero);
    expect(
      states.any((state) => identical(state.occurrenceToken, outgoing.token)),
      isTrue,
    );
    expect(states.last.status, PlaybackStatus.idle);
    expect(states.last.occurrenceToken, isNull);
  });

  test(
    'late append after synchronous cancellation cannot pass native load gate',
    () async {
      final entered = Completer<void>();
      final release = Completer<void>();
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      host.beforeAppend = () async {
        entered.complete();
        await release.future;
      };
      host.activateOnAppend = true;
      final candidate = plan('b');
      final preparing = expectLater(
        engine.prepareNext(candidate),
        throwsStateError,
      );
      await entered.future;
      final cancelling = engine.cancelPreparedNext(candidate.planToken);
      release.complete();
      await Future.wait([preparing, cancelling]);
      expect(client.gates.last, isFalse);
      expect(client.paused, isTrue);
      expect(transitions, isEmpty);
      expect(engine.currentOccurrence!.trackId, 'a');
    },
  );

  test(
    'native switch before append acknowledgement is not stopped as stale',
    () async {
      host.activateOnAppend = true;
      final candidate = plan('b');
      final prepared = await engine.prepareNext(candidate);
      await Future<void>.delayed(Duration.zero);
      expect(prepared.planToken, same(candidate.planToken));
      expect(transitions, hasLength(1));
      expect(engine.currentOccurrence, same(candidate.toOccurrence));
      expect(host.calls.where((call) => call == 'stop'), isEmpty);
      client.property(client.ids.single, 'time-pos', 0.125);
      await Future<void>.delayed(Duration.zero);
      expect(states.last.status, PlaybackStatus.playing);
      expect(states.last.position, const Duration(milliseconds: 125));
    },
  );

  test('a deferred start cannot reset an already loaded successor', () async {
    host.startBeforeAppendVisible = true;
    host.activateOnAppend = true;
    final candidate = plan('b');
    await engine.prepareNext(candidate);
    await Future<void>.delayed(Duration.zero);
    client.property(client.ids.single, 'time-pos', 0.25);
    await Future<void>.delayed(Duration.zero);
    expect(transitions, hasLength(1));
    expect(engine.currentOccurrence, same(candidate.toOccurrence));
    expect(states.last.status, PlaybackStatus.playing);
    expect(states.last.position, const Duration(milliseconds: 250));
  });

  test('HTTP sources require a configured transport bridge', () async {
    for (final uri in [Uri.parse('https://example.test/next.wav')]) {
      final candidate = SuccessorPlan(
        planToken: Object(),
        fromOccurrence: engine.currentOccurrence!,
        toOccurrence: PlaybackOccurrence(trackId: 'b'),
        source: PlaybackSource(trackId: 'b', uri: uri),
      );
      expect(
        engine.successorCapability.supportsSource(candidate.source),
        isFalse,
      );
      await expectLater(engine.prepareNext(candidate), throwsStateError);
    }
    expect(host.calls, ['open']);
  });

  test(
    'resume accepts a newly confirmed EOF during native pause readback',
    () async {
      client.completeDuringResume = true;
      await expectLater(engine.play(), completes);
      await Future<void>.delayed(Duration.zero);
      expect(states.last.status, PlaybackStatus.completed);
    },
  );

  SuccessorPlan fdPlan(String id, int fd) => SuccessorPlan(
    planToken: Object(),
    fromOccurrence: engine.currentOccurrence!,
    toOccurrence: PlaybackOccurrence(trackId: id),
    source: PlaybackSource(trackId: id, uri: Uri.parse('fd://$fd')),
  );

  test(
    'FD admission verifies disabled prefetch before native append',
    () async {
      final next = fdPlan('document', 42);
      host.beforeAppend = () async => expect(client.prefetchEnabled, isFalse);
      final prepared = await engine.prepareNext(next);
      expect(prepared.level, SuccessorPreparationLevel.nativeQueued);
      expect(client.prefetchChanges, [false]);
      expect(engine.successorCapability.gaplessVerified, isFalse);
    },
  );

  test('unconfirmed prefetch rejects FD before native append', () async {
    final next = fdPlan('document', 42);
    final retired = <PlaybackOccurrence>[];
    final subscription = engine.retiredOccurrences.listen(retired.add);
    addTearDown(subscription.cancel);
    client.failPrefetch = true;
    await expectLater(engine.prepareNext(next), throwsStateError);
    expect(host.calls, ['open']);
    expect(retired, [same(next.toOccurrence)]);
  });

  test('FD rejected before primary open publishes safe retirement', () async {
    final retired = <PlaybackOccurrence>[];
    final subscription = engine.retiredOccurrences.listen(retired.add);
    addTearDown(subscription.cancel);
    client.failPrefetch = true;
    await expectLater(
      engine.load(
        PlaybackSource(trackId: 'document', uri: Uri.parse('fd://42')),
      ),
      throwsStateError,
    );
    expect(host.calls, ['open']);
    expect(retired, [same(engine.currentOccurrence)]);
  });

  test('unconfirmed primary FD handoff keeps prefetch disabled', () async {
    final retired = <PlaybackOccurrence>[];
    final subscription = engine.retiredOccurrences.listen(retired.add);
    addTearDown(subscription.cancel);
    host.beforeOpen = () async =>
        throw StateError('Open acknowledgement failed');
    await expectLater(
      engine.load(
        PlaybackSource(trackId: 'document', uri: Uri.parse('fd://42')),
      ),
      throwsStateError,
    );
    expect(retired, isEmpty);
    expect(client.prefetchEnabled, isFalse);
    expect(engine.successorCapability.nativeAvailable, isFalse);
  });

  test('superseded failed FD open binds its old resource identity', () async {
    final retired = <PlaybackOccurrence>[];
    final subscription = engine.retiredOccurrences.listen(retired.add);
    addTearDown(subscription.cancel);
    final entered = Completer<void>();
    final gate = Completer<void>();
    host.activateOnOpen = false;
    host.afterOpen = () async {
      entered.complete();
      await gate.future;
      throw StateError('Late native acknowledgement failure');
    };
    final oldLoading = engine.load(
      PlaybackSource(trackId: 'document', uri: Uri.parse('fd://42')),
    );
    final rejected = expectLater(oldLoading, throwsStateError);
    await entered.future;
    final oldOccurrence = engine.currentOccurrence!;
    final oldId = client.ids.single;
    final replacement = engine.load(_source('c'));
    final newOccurrence = engine.currentOccurrence!;
    host.afterOpen = null;
    gate.complete();
    await rejected;
    await replacement;
    expect(retired, isEmpty);
    expect(client.prefetchEnabled, isFalse);
    client.eof(oldId);
    expect(retired, [same(oldOccurrence)]);
    expect(engine.currentOccurrence, same(newOccurrence));
    expect(client.prefetchEnabled, isTrue);
  });

  test('unconfirmed candidate FD handoff keeps prefetch disabled', () async {
    final retired = <PlaybackOccurrence>[];
    final subscription = engine.retiredOccurrences.listen(retired.add);
    addTearDown(subscription.cancel);
    host.beforeAppend = () async =>
        throw StateError('Append acknowledgement failed');
    await expectLater(
      engine.prepareNext(fdPlan('document', 42)),
      throwsStateError,
    );
    expect(retired, isEmpty);
    expect(client.prefetchEnabled, isFalse);
    expect(engine.successorCapability.nativeAvailable, isFalse);
  });

  test('END_FILE before append acknowledgement retires once after identity binding', () async {
    final retired = <PlaybackOccurrence>[];
    final subscription = engine.retiredOccurrences.listen(retired.add);
    addTearDown(subscription.cancel);
    final next = fdPlan('document', 42);
    host.afterAppend = () async => client.eof(client.ids.last);
    await engine.prepareNext(next);
    expect(retired, [same(next.toOccurrence)]);
    client.eof(client.ids.last);
    expect(retired, hasLength(1));
  });

  test('initial FD load suppresses prefetch before native open', () async {
    await engine.load(
      PlaybackSource(trackId: 'document', uri: Uri.parse('fd://42')),
    );
    expect(client.prefetchEnabled, isFalse);
    expect(engine.currentOccurrence!.trackId, 'document');
    expect(engine.successorCapability.supportsFileDescriptors, isTrue);
  });

  test('unstarted FD retires only after confirmed playlist removal', () async {
    final retired = <PlaybackOccurrence>[];
    final subscription = engine.retiredOccurrences.listen(retired.add);
    addTearDown(subscription.cancel);
    final next = fdPlan('document', 42);
    await engine.prepareNext(next);
    final gate = Completer<void>();
    host.beforeRemove = () => gate.future;
    final cancelling = engine.cancelPreparedNext();
    await Future<void>.delayed(Duration.zero);
    expect(retired, isEmpty);
    expect(client.prefetchEnabled, isFalse);
    gate.complete();
    await cancelling;
    expect(retired, [same(next.toOccurrence)]);
    expect(client.prefetchEnabled, isTrue);
  });

  test(
    'optimistic remove acknowledgement cannot retire an FD still listed',
    () async {
      final retired = <PlaybackOccurrence>[];
      final subscription = engine.retiredOccurrences.listen(retired.add);
      addTearDown(subscription.cancel);
      await engine.prepareNext(fdPlan('document', 42));
      host.ignoreRemove = true;
      await engine.cancelPreparedNext();
      expect(retired, isEmpty);
      expect(client.prefetchEnabled, isFalse);
    },
  );

  test(
    'started FD cancellation retains its lease until matching END_FILE',
    () async {
      final retired = <PlaybackOccurrence>[];
      final subscription = engine.retiredOccurrences.listen(retired.add);
      addTearDown(subscription.cancel);
      final next = fdPlan('document', 42);
      await engine.prepareNext(next);
      final id = client.ids.last;
      client.controller.add(
        NativePlaybackEvent(NativePlaybackEventKind.started, entryId: id),
      );
      await engine.cancelPreparedNext();
      expect(retired, isEmpty);
      expect(client.prefetchEnabled, isFalse);
      client.eof(id);
      expect(retired, [same(next.toOccurrence)]);
      expect(client.prefetchEnabled, isTrue);
    },
  );

  test('FD transition does not retire outgoing until END_FILE', () async {
    await engine.load(
      PlaybackSource(trackId: 'document', uri: Uri.parse('fd://42')),
    );
    final original = engine.currentOccurrence!;
    final originalId = client.ids.single;
    final retired = <PlaybackOccurrence>[];
    final subscription = engine.retiredOccurrences.listen(retired.add);
    addTearDown(subscription.cancel);
    await engine.prepareNext(plan('b'));
    client.activate(client.ids.last);
    await Future<void>.delayed(Duration.zero);
    expect(retired, isEmpty);
    expect(client.prefetchEnabled, isFalse);
    client.eof(originalId);
    expect(retired, [same(original)]);
    expect(client.prefetchEnabled, isTrue);
  });

  test('FD survives successful load and stop until its old END_FILE', () async {
    await engine.load(
      PlaybackSource(trackId: 'document', uri: Uri.parse('fd://42')),
    );
    final original = engine.currentOccurrence!;
    final originalId = client.ids.single;
    final retired = <PlaybackOccurrence>[];
    final subscription = engine.retiredOccurrences.listen(retired.add);
    addTearDown(subscription.cancel);
    await engine.load(_source('c'));
    await engine.stop();
    expect(retired, isEmpty);
    expect(client.prefetchEnabled, isFalse);
    client.eof(originalId);
    expect(retired, [same(original)]);
  });

  test('native failure retains FD until owning player disposal', () async {
    await engine.load(
      PlaybackSource(trackId: 'document', uri: Uri.parse('fd://42')),
    );
    final original = engine.currentOccurrence!;
    final retired = <PlaybackOccurrence>[];
    final subscription = engine.retiredOccurrences.listen(retired.add);
    client.controller.add(
      const NativePlaybackEvent(NativePlaybackEventKind.failure),
    );
    await engine.stop();
    expect(retired, isEmpty);
    await engine.dispose();
    expect(retired, contains(same(original)));
    await subscription.cancel();
  });

  test(
    'failed native disposal never becomes a successful retirement on retry',
    () async {
      final brokenClient = _Client();
      final brokenHost = _Host(brokenClient)..failDispose = true;
      final brokenEngine = MediaKitPlaybackEngine(
        player: Player(platformPlayer: brokenHost),
        successorClient: brokenClient,
      );
      final retired = <PlaybackOccurrence>[];
      final subscription = brokenEngine.retiredOccurrences.listen(retired.add);
      await brokenEngine.load(
        PlaybackSource(trackId: 'document', uri: Uri.parse('fd://42')),
      );
      final first = brokenEngine.dispose();
      await expectLater(first, throwsStateError);
      final second = brokenEngine.dispose();
      expect(second, same(first));
      await expectLater(second, throwsStateError);
      expect(retired, isEmpty);
      await subscription.cancel();
    },
  );

  test(
    'unexpected event transport failure pauses and revokes capability',
    () async {
      client.controller.add(
        const NativePlaybackEvent(NativePlaybackEventKind.failure),
      );
      await Future<void>.delayed(Duration.zero);
      expect(client.paused, isTrue);
      expect(engine.successorCapability.nativeAvailable, isFalse);
      expect(states.last.status, PlaybackStatus.error);
    },
  );

  test(
    'a throwing native load gate is closed before ordinary reload',
    () async {
      await engine.prepareNext(plan('b'));
      client.failLoadAdmission = true;
      client.activate(client.ids.last);
      await Future<void>.delayed(Duration.zero);
      expect(client.closed, isTrue);
      expect(client.paused, isTrue);
      expect(engine.successorCapability.nativeAvailable, isFalse);
      expect(states.last.status, PlaybackStatus.error);
      await engine.load(_source('c'));
      expect(engine.currentOccurrence!.trackId, 'c');
      expect(host.calls.where((call) => call == 'open'), hasLength(2));
    },
  );
}
