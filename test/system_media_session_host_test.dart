import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/playback/data/system_media_session_host.dart';
import 'package:tuneberth/features/playback/domain/playback_engine.dart';
import 'package:tuneberth/features/playback/domain/system_media_health.dart';
import 'package:tuneberth/features/playback/domain/system_media_session.dart';

const _first = MusicTrack(
  id: 'local:first',
  sourceId: 'first',
  sourceType: MusicSourceType.local,
  title: 'First graph',
);
const _second = MusicTrack(
  id: 'local:second',
  sourceId: 'second',
  sourceType: MusicSourceType.local,
  title: 'Second graph',
);

final class _Session implements SystemMediaSession, SystemMediaDiagnostics {
  final calls = <String>[];
  final bindings = <SystemMediaControls>[];
  final changes = StreamController<SystemMediaHealth>.broadcast(sync: true);
  MusicTrack? metadata;
  List<MusicTrack> queue = const [];
  PlaybackState state = const PlaybackState(status: PlaybackStatus.idle);
  Completer<void>? metadataGate;
  Completer<void>? metadataReached;
  Completer<void>? reconnectGate;
  Completer<void>? reconnectReached;
  bool failClear = false;
  bool failNextPublication = false;
  bool failBind = false;
  bool failDispose = false;
  int disposals = 0;
  int reconnects = 0;
  int republishes = 0;

  @override
  void bindControls(SystemMediaControls controls) {
    calls.add('bind');
    bindings.add(controls);
    if (failBind) throw StateError('Injected binding failure');
  }

  @override
  Future<void> updateMetadata(MusicTrack? track) async {
    calls.add('metadata:${track?.id}');
    if (track != null) {
      if (!(metadataReached?.isCompleted ?? true)) metadataReached!.complete();
      await metadataGate?.future;
      if (failNextPublication) {
        failNextPublication = false;
        throw StateError('Injected publication failure');
      }
    }
    if (track == null && failClear) throw StateError('Injected clear failure');
    metadata = track;
  }

  @override
  Future<void> updateQueueMetadata(
    List<MusicTrack> tracks,
    int currentIndex,
  ) async {
    calls.add(
      'queue:${tracks.map((track) => track.id).join(',')}:$currentIndex',
    );
    queue = List.of(tracks);
  }

  @override
  Future<void> updatePlaybackState(
    PlaybackState value, {
    bool canGoNext = false,
    bool canGoPrevious = false,
  }) async {
    calls.add('state:${value.status.name}:$canGoNext:$canGoPrevious');
    state = value;
  }

  @override
  SystemMediaHealth get health => const SystemMediaHealth(
    status: SystemMediaStatus.degraded,
    message: 'Test media integration can reconnect',
    canReconnect: true,
    canRepublish: true,
  );

  @override
  Stream<SystemMediaHealth> get healthChanges => changes.stream;

  @override
  Future<void> reconnect() async {
    reconnects++;
    if (!(reconnectReached?.isCompleted ?? true)) reconnectReached!.complete();
    await reconnectGate?.future;
  }

  @override
  Future<void> republishLatest() async => republishes++;

  @override
  Future<void> dispose() async {
    calls.add('dispose');
    disposals++;
    await changes.close();
    if (failDispose) throw StateError('Injected process disposal failure');
  }
}

SystemMediaControls _controls(
  List<String> calls, {
  Future<void> Function()? play,
  bool rate = true,
}) => SystemMediaControls(
  play: play ?? () async => calls.add('play'),
  pause: () async => calls.add('pause'),
  stop: () async => calls.add('stop'),
  next: () async => calls.add('next'),
  previous: () async => calls.add('previous'),
  seek: (position) async => calls.add('seek:${position.inMicroseconds}'),
  skipToQueueItem: (index) async => calls.add('queue:$index'),
  setPlaybackRate: rate ? (value) async => calls.add('rate:$value') : null,
);

Future<void> _turn() => Future<void>.delayed(Duration.zero);

void main() {
  test(
    'two graphs reuse the real session and close it only at process exit',
    () async {
      final session = _Session();
      final host = SystemMediaSessionHost(session: session);
      final firstCalls = <String>[];
      final first = await host.acquire();
      first.bindControls(_controls(firstCalls));
      final staleControls = session.bindings.last;
      await first.updateMetadata(_first);
      await first.updateQueueMetadata([_first], 0);
      await first.updatePlaybackState(
        const PlaybackState(status: PlaybackStatus.playing),
        canGoNext: true,
      );
      await staleControls.play();
      expect(firstCalls, ['play']);
      await first.dispose();
      expect(session.disposals, 0);
      expect(session.metadata, isNull);
      expect(session.queue, isEmpty);
      expect(session.state.status, PlaybackStatus.idle);

      final secondCalls = <String>[];
      final second = await host.acquire();
      expect(second.generation, greaterThan(first.generation));
      second.bindControls(_controls(secondCalls));
      await second.updateMetadata(_second);
      await first.updateMetadata(_first);
      await staleControls.play();
      await staleControls.seek(const Duration(seconds: 99));
      expect(session.metadata, same(_second));
      expect(firstCalls, ['play']);
      expect(secondCalls, isEmpty);
      await session.bindings.last.play();
      expect(secondCalls, ['play']);
      final closing = host.close();
      expect(identical(closing, host.close()), isTrue);
      await closing;
      expect(session.disposals, 1);
      await second.dispose();
      expect(session.disposals, 1);
      await expectLater(host.acquire(), throwsStateError);
    },
  );

  test(
    'retirement waits for accepted publications before clearing and rebinding',
    () async {
      final session = _Session()
        ..metadataGate = Completer<void>()
        ..metadataReached = Completer<void>();
      final host = SystemMediaSessionHost(session: session);
      final lease = await host.acquire();
      final metadata = lease.updateMetadata(_first);
      await session.metadataReached!.future;
      final queue = lease.updateQueueMetadata([_first], 0);
      final state = lease.updatePlaybackState(
        const PlaybackState(status: PlaybackStatus.playing),
      );
      var retired = false;
      final retirement = lease.dispose().then((_) => retired = true);
      await lease.updateMetadata(_second);
      await expectLater(host.acquire(), throwsStateError);
      await _turn();
      expect(retired, isFalse);
      expect(session.calls, ['bind', 'metadata:local:first']);
      session.metadataGate!.complete();
      await Future.wait([metadata, queue, state, retirement]);
      expect(
        session.calls.indexOf('state:playing:false:false'),
        lessThan(session.calls.indexOf('metadata:null')),
      );
      expect(session.metadata, isNull);
      expect(session.queue, isEmpty);
      final next = await host.acquire();
      await next.updateMetadata(_second);
      expect(session.metadata, same(_second));
      await host.close();
    },
  );

  test(
    'a control that reenters disposal is registered before its callback runs',
    () async {
      final session = _Session();
      final host = SystemMediaSessionHost(session: session);
      final lease = await host.acquire();
      final gate = Completer<void>();
      final reached = Completer<void>();
      Future<void>? retirement;
      var retired = false;
      var plays = 0;
      lease.bindControls(
        _controls(
          [],
          play: () async {
            plays++;
            retirement = lease.dispose().then((_) => retired = true);
            reached.complete();
            await gate.future;
          },
        ),
      );
      final captured = session.bindings.last;
      final playing = captured.play();
      await reached.future;
      await captured.play();
      await _turn();
      expect(plays, 1);
      expect(retired, isFalse);
      expect(session.calls.where((call) => call == 'metadata:null'), isEmpty);
      await expectLater(host.acquire(), throwsStateError);
      gate.complete();
      await playing;
      await retirement;
      expect(retired, isTrue);
      await host.close();
    },
  );

  test(
    'dormant candidate publication and cleanup never touch the global session',
    () async {
      final session = _Session();
      final host = SystemMediaSessionHost(session: session);
      final candidate = await host.acquire(activate: false);
      candidate.bindControls(_controls([]));
      await candidate.updateMetadata(_first);
      await candidate.updateQueueMetadata([_first], 0);
      await candidate.updatePlaybackState(
        const PlaybackState(status: PlaybackStatus.paused),
      );
      await candidate.reconnect();
      await candidate.republishLatest();
      await expectLater(host.acquire(), throwsStateError);
      expect(session.calls, isEmpty);
      await candidate.dispose();
      expect(session.calls, isEmpty);
      expect(session.reconnects, 0);
      expect(session.republishes, 0);
      final next = await host.acquire();
      await next.updateMetadata(_second);
      expect(session.metadata, same(_second));
      await host.close();
    },
  );

  test('activation binds controls without replaying snapshots from candidate preparation', () async {
    final session = _Session();
    final host = SystemMediaSessionHost(session: session);
    final candidate = await host.acquire(activate: false);
    final calls = <String>[];
    candidate.bindControls(_controls(calls));
    await candidate.updateMetadata(_first);
    await candidate.activate();
    await candidate.activate();
    expect(session.calls, ['bind']);
    expect(session.metadata, isNull);
    await session.bindings.last.play();
    expect(calls, ['play']);
    await candidate.updateMetadata(_second);
    expect(session.metadata, same(_second));
    await host.close();
  });

  test(
    'failed publication does not poison later snapshots or physical retirement',
    () async {
      final session = _Session()..failNextPublication = true;
      final host = SystemMediaSessionHost(session: session);
      final lease = await host.acquire();
      await expectLater(lease.updateMetadata(_first), throwsStateError);
      await lease.updateMetadata(_second);
      expect(session.metadata, same(_second));
      await lease.dispose();
      expect(session.metadata, isNull);
      expect(session.state.status, PlaybackStatus.idle);
      expect(session.disposals, 0);
      await host.close();
    },
  );

  test('failed native clear retains its lease and actual clear must succeed on retry', () async {
    final session = _Session();
    final host = SystemMediaSessionHost(session: session);
    final lease = await host.acquire();
    final calls = <String>[];
    lease.bindControls(_controls(calls));
    final captured = session.bindings.last;
    await lease.updateMetadata(_first);
    session.failClear = true;
    await expectLater(lease.dispose(), throwsStateError);
    final clearAttempts = session.calls
        .where((call) => call == 'metadata:null')
        .length;
    expect(session.calls.last, 'state:idle:false:false');
    expect(session.metadata, same(_first));
    expect(session.disposals, 0);
    await captured.play();
    expect(calls, isEmpty);
    await expectLater(host.acquire(), throwsStateError);
    await expectLater(lease.activate(), throwsStateError);
    await expectLater(lease.dispose(), throwsStateError);
    expect(
      session.calls.where((call) => call == 'metadata:null').length,
      greaterThan(clearAttempts),
    );
    session.failClear = false;
    await lease.dispose();
    expect(session.metadata, isNull);
    final second = await host.acquire();
    await second.updateMetadata(_second);
    expect(session.metadata, same(_second));
    await host.close();
  });

  test('process close fences immediately and drains real work before disposing delegate', () async {
    final session = _Session()
      ..metadataGate = Completer<void>()
      ..metadataReached = Completer<void>();
    final host = SystemMediaSessionHost(session: session);
    final lease = await host.acquire();
    final controlGate = Completer<void>();
    final controlReached = Completer<void>();
    var controls = 0;
    lease.bindControls(
      _controls(
        [],
        play: () async {
          controls++;
          controlReached.complete();
          await controlGate.future;
        },
      ),
    );
    final captured = session.bindings.last;
    final playing = captured.play();
    final publication = lease.updateMetadata(_first);
    await Future.wait([controlReached.future, session.metadataReached!.future]);
    var closed = false;
    final closing = host.close().then((_) => closed = true);
    await captured.play();
    await lease.updateMetadata(_second);
    await expectLater(host.acquire(), throwsStateError);
    session.metadataGate!.complete();
    await publication;
    await _turn();
    expect(controls, 1);
    expect(closed, isFalse);
    expect(session.disposals, 0);
    controlGate.complete();
    await playing;
    await closing;
    expect(session.disposals, 1);
    expect(session.calls.last, 'dispose');
    expect(session.metadata, isNull);
  });

  test('queue publication snapshots mutable input before an earlier operation releases', () async {
    final session = _Session()
      ..metadataGate = Completer<void>()
      ..metadataReached = Completer<void>();
    final host = SystemMediaSessionHost(session: session);
    final lease = await host.acquire();
    final publication = lease.updateMetadata(_first);
    await session.metadataReached!.future;
    final input = <MusicTrack>[_first];
    final queue = lease.updateQueueMetadata(input, 0);
    input[0] = _second;
    session.metadataGate!.complete();
    await Future.wait([publication, queue]);
    expect(session.queue.single, same(_first));
    await host.close();
  });

  test(
    'old control proxies remain revoked after rebinding within the same graph',
    () async {
      final session = _Session();
      final host = SystemMediaSessionHost(session: session);
      final lease = await host.acquire();
      final oldCalls = <String>[];
      final newCalls = <String>[];
      lease.bindControls(_controls(oldCalls));
      final old = session.bindings.last;
      lease.bindControls(_controls(newCalls));
      final current = session.bindings.last;
      await old.play();
      await old.setPlaybackRate!(2);
      expect(oldCalls, isEmpty);
      expect(newCalls, isEmpty);
      await current.play();
      await current.pause();
      await current.stop();
      await current.next();
      await current.previous();
      await current.seek(const Duration(microseconds: 123));
      await current.skipToQueueItem(4);
      await current.setPlaybackRate!(1.5);
      expect(newCalls, [
        'play',
        'pause',
        'stop',
        'next',
        'previous',
        'seek:123',
        'queue:4',
        'rate:1.5',
      ]);
      lease.bindControls(_controls(newCalls, rate: false));
      expect(session.bindings.last.setPlaybackRate, isNull);
      await host.close();
    },
  );

  test('diagnostics remain visible but retirement drains accepted recovery and fences stale calls', () async {
    final session = _Session()
      ..reconnectGate = Completer<void>()
      ..reconnectReached = Completer<void>();
    final host = SystemMediaSessionHost(session: session);
    final lease = await host.acquire();
    expect(lease.health.message, session.health.message);
    expect(lease.health.canReconnect, isTrue);
    final observed = <SystemMediaStatus>[];
    final subscription = lease.healthChanges.listen(
      (health) => observed.add(health.status),
    );
    session.changes.add(
      const SystemMediaHealth(
        status: SystemMediaStatus.ready,
        message: 'ready',
      ),
    );
    final recovery = lease.reconnect();
    await session.reconnectReached!.future;
    var retired = false;
    final retirement = lease.dispose().then((_) => retired = true);
    session.changes.add(
      const SystemMediaHealth(
        status: SystemMediaStatus.degraded,
        message: 'late',
      ),
    );
    await lease.republishLatest();
    await _turn();
    expect(retired, isFalse);
    expect(lease.health.status, SystemMediaStatus.closed);
    expect(observed, [SystemMediaStatus.ready, SystemMediaStatus.closed]);
    session.reconnectGate!.complete();
    await Future.wait([recovery, retirement]);
    final second = await host.acquire();
    await lease.reconnect();
    await lease.republishLatest();
    expect(session.reconnects, 1);
    expect(session.republishes, 0);
    await second.republishLatest();
    expect(session.republishes, 1);
    await subscription.cancel();
    await host.close();
  });

  test('confirmed real disposal makes a failed lease clear terminal without publishing again', () async {
    final session = _Session();
    final host = SystemMediaSessionHost(session: session);
    await host.acquire();
    session.failClear = true;
    final closing = host.close();
    expect(identical(closing, host.close()), isTrue);
    await expectLater(closing, throwsStateError);
    expect(session.disposals, 1);
    final callsAtDisposal = session.calls.toList();
    await host.close();
    expect(session.disposals, 1);
    expect(session.calls, callsAtDisposal);
    await expectLater(host.acquire(), throwsStateError);
  });

  test('failed real disposal is explicitly retried without clearing possibly closed subjects', () async {
    final session = _Session()..failDispose = true;
    final host = SystemMediaSessionHost(session: session);
    await host.acquire();
    await expectLater(host.close(), throwsStateError);
    expect(session.disposals, 1);
    final clears = session.calls
        .where((call) => call == 'metadata:null')
        .length;
    await expectLater(host.close(), throwsStateError);
    expect(session.disposals, 2);
    session.failDispose = false;
    await host.close();
    expect(session.disposals, 3);
    expect(
      session.calls.where((call) => call == 'metadata:null').length,
      clears,
    );
    await host.close();
    expect(session.disposals, 3);
  });

  test('a plain optional no-op session can be leased without invented health readiness', () async {
    final host = SystemMediaSessionHost(
      session: const NoopSystemMediaSession(),
    );
    final lease = await host.acquire();
    expect(lease.health.status, SystemMediaStatus.unconfirmed);
    await lease.reconnect();
    await lease.republishLatest();
    await lease.dispose();
    await host.close();
  });
}
