import 'dart:async';

import 'package:audio_service_platform_interface/audio_service_platform_interface.dart';
import 'package:flutter/foundation.dart' show SynchronousFuture;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/features/playback/data/recoverable_audio_service_platform.dart';
import 'package:tuneberth/features/playback/domain/system_media_health.dart';

final _configuration = ConfigureRequest(
  config: AudioServiceConfigMessage(androidNotificationChannelName: '听泊音乐播放'),
);

SetMediaItemRequest _item(String id, {int? revision, int? queueRevision}) =>
    SetMediaItemRequest(
      mediaItem: MediaItemMessage(
        id: id,
        title: id,
        extras: {
          RecoverableAudioServicePlatform.metadataRevisionKey: ?revision,
          RecoverableAudioServicePlatform.queueRevisionKey: ?queueRevision,
        },
      ),
    );

SetQueueRequest _queue(List<String> ids, {int? revision}) => SetQueueRequest(
  queue: ids
      .map((id) => _item(id, queueRevision: revision).mediaItem)
      .toList(growable: false),
);

SetStateRequest _state({
  bool playing = true,
  bool idle = false,
  int position = 0,
  DateTime? time,
}) => SetStateRequest(
  state: PlaybackStateMessage(
    processingState: idle
        ? AudioProcessingStateMessage.idle
        : AudioProcessingStateMessage.ready,
    playing: playing && !idle,
    updatePosition: Duration(seconds: position),
    updateTime: time,
  ),
);

Future<void> _turn() => Future<void>.delayed(Duration.zero);

Future<void> _until(bool Function() predicate) async {
  for (var i = 0; i < 30; i++) {
    if (predicate()) return;
    await _turn();
  }
  fail('The expected asynchronous operation did not start');
}

final class _Callbacks implements AudioHandlerCallbacks {
  var plays = 0;

  @override
  Future<void> play(PlayRequest request) async => plays++;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _Delegate extends AudioServicePlatform {
  _Delegate(this.reportError);

  final void Function(Object, StackTrace) reportError;
  final calls = <String>[];
  final applied = <String>[];
  final installedCallbacks = <AudioHandlerCallbacks>[];
  final queues = <SetQueueRequest>[];
  final metadata = <SetMediaItemRequest>[];
  final states = <SetStateRequest>[];
  Future<void> Function()? configureHook;
  Future<void> Function(SetQueueRequest)? queueHook;
  Future<void> Function(SetMediaItemRequest)? metadataHook;
  Future<void> Function(SetStateRequest)? stateHook;
  Future<void> Function()? stopHook;
  Future<void> Function()? closeHook;
  Future<void> Function()? childrenHook;
  var configurationCount = 0;
  var stopCount = 0;
  var closeCount = 0;
  var activeOperations = 0;
  var maxActiveOperations = 0;

  Future<void> _operation(
    String name, [
    Future<void> Function()? action,
  ]) async {
    calls.add(name);
    activeOperations++;
    if (activeOperations > maxActiveOperations) {
      maxActiveOperations = activeOperations;
    }
    try {
      await action?.call();
      applied.add(name);
    } finally {
      activeOperations--;
    }
  }

  @override
  Future<void> configure(ConfigureRequest request) async {
    configurationCount++;
    await _operation('configure', configureHook);
  }

  @override
  void setHandlerCallbacks(AudioHandlerCallbacks callbacks) =>
      installedCallbacks.add(callbacks);

  @override
  Future<void> setQueue(SetQueueRequest request) async {
    queues.add(request);
    await _operation(
      'queue:${request.queue.map((item) => item.id).join(',')}',
      () async => queueHook?.call(request),
    );
  }

  @override
  Future<void> setMediaItem(SetMediaItemRequest request) async {
    metadata.add(request);
    await _operation(
      'metadata:${request.mediaItem.id}',
      () async => metadataHook?.call(request),
    );
  }

  @override
  Future<void> setState(SetStateRequest request) async {
    states.add(request);
    await _operation(
      'state:${request.state.processingState.name}:${request.state.updatePosition.inSeconds}',
      () async => stateHook?.call(request),
    );
  }

  @override
  Future<void> stopService(StopServiceRequest request) async {
    stopCount++;
    await _operation('stop', stopHook);
  }

  @override
  Future<void> setAndroidPlaybackInfo(SetAndroidPlaybackInfoRequest request) =>
      _operation('playbackInfo');

  @override
  Future<void> androidForceEnableMediaButtons(
    AndroidForceEnableMediaButtonsRequest request,
  ) => _operation('buttons');

  @override
  Future<void> notifyChildrenChanged(NotifyChildrenChangedRequest request) =>
      _operation('children', childrenHook);

  Future<void> close() async {
    closeCount++;
    await _operation('close', closeHook);
  }
}

final class _Rig {
  _Rig({
    SystemMediaPlatform platform = SystemMediaPlatform.linux,
    Duration timeout = const Duration(seconds: 1),
    this.prepare,
    bool nativeClose = true,
  }) {
    proxy = RecoverableAudioServicePlatform(
      platform: platform,
      operationTimeout: timeout,
      delegateFactory: (onError) {
        final delegate = _Delegate(onError);
        prepare?.call(delegates.length, delegate);
        delegates.add(delegate);
        return delegate;
      },
      closeDelegate: nativeClose
          ? (delegate) => (delegate as _Delegate).close()
          : null,
    );
  }

  final void Function(int index, _Delegate delegate)? prepare;
  final delegates = <_Delegate>[];
  final barriers = <Completer<void>>[];
  late final RecoverableAudioServicePlatform proxy;

  _Delegate get first => delegates.first;
  _Delegate get last => delegates.last;

  Completer<void> barrier() {
    final completer = Completer<void>();
    barriers.add(completer);
    return completer;
  }

  Future<void> configure() => proxy.configure(_configuration);

  Future<void> close() async {
    for (final barrier in barriers) {
      if (!barrier.isCompleted) barrier.complete();
    }
    for (final delegate in delegates) {
      delegate.stateHook = null;
      delegate.stopHook = null;
      delegate.closeHook = null;
      delegate.childrenHook = null;
    }
    await proxy.close();
  }
}

/// Matches NoOpAudioService's synchronous Future contract. An async fake would
/// hide listeners which read their own not-yet-assigned completion Future.
final class _SynchronousDelegate extends AudioServicePlatform {
  final calls = <String>[];
  final metadata = <MediaItemMessage>[];
  final states = <PlaybackStateMessage>[];
  final queues = <List<MediaItemMessage>>[];
  AudioHandlerCallbacks? callbacks;
  var failConfigure = false;
  var failMetadata = false;
  var failStop = false;
  var configureCount = 0;
  var closeCount = 0;

  Future<void> _done(String operation) {
    calls.add(operation);
    return SynchronousFuture<void>(null);
  }

  @override
  void setHandlerCallbacks(AudioHandlerCallbacks callbacks) {
    this.callbacks = callbacks;
  }

  @override
  Future<void> configure(ConfigureRequest request) {
    configureCount++;
    if (failConfigure) throw StateError('Synchronous configure failure');
    return _done('configure');
  }

  @override
  Future<void> setMediaItem(SetMediaItemRequest request) {
    if (failMetadata) throw StateError('Synchronous metadata failure');
    metadata.add(request.mediaItem);
    return _done('metadata:${request.mediaItem.id}');
  }

  @override
  Future<void> setState(SetStateRequest request) {
    states.add(request.state);
    return _done('state:${request.state.processingState.name}');
  }

  @override
  Future<void> setQueue(SetQueueRequest request) {
    queues.add(request.queue);
    return _done('queue');
  }

  @override
  Future<void> stopService(StopServiceRequest request) {
    if (failStop) throw StateError('Synchronous stop failure');
    return _done('stop');
  }

  @override
  Future<void> setAndroidPlaybackInfo(SetAndroidPlaybackInfoRequest request) =>
      _done('playbackInfo');

  @override
  Future<void> androidForceEnableMediaButtons(
    AndroidForceEnableMediaButtonsRequest request,
  ) => _done('buttons');

  @override
  Future<void> notifyChildrenChanged(NotifyChildrenChangedRequest request) =>
      _done('children');

  Future<void> close() {
    closeCount++;
    return _done('close');
  }
}

void main() {
  test('SynchronousFuture configure, publication and release keep the real native outcome', () async {
    final delegate = _SynchronousDelegate();
    final proxy = RecoverableAudioServicePlatform(
      platform: SystemMediaPlatform.windows,
      delegateFactory: (_) => delegate,
      closeDelegate: (_) => delegate.close(),
    );
    addTearDown(proxy.close);
    final callbacks = _Callbacks();
    proxy.setHandlerCallbacks(callbacks);
    await proxy.configure(_configuration);
    expect(proxy.health.status, SystemMediaStatus.unconfirmed);
    await proxy.setQueue(_queue(['sync']));
    await proxy.setMediaItem(_item('sync'));
    await proxy.setState(_state(position: 12));
    await proxy.republishLatest();
    expect(delegate.metadata.last.id, 'sync');
    expect(delegate.states.last.updatePosition, const Duration(seconds: 12));
    expect(delegate.queues.last.single.id, 'sync');
    expect(delegate.configureCount, 1);
    expect(proxy.health.status, SystemMediaStatus.unconfirmed);
    await proxy.close();
    expect(delegate.calls.sublist(delegate.calls.length - 3), [
      'state:idle',
      'stop',
      'close',
    ]);
    expect(delegate.closeCount, 1);
    expect(proxy.health.status, SystemMediaStatus.closed);
    await delegate.callbacks!.play(const PlayRequest());
    expect(callbacks.plays, 0);
  });

  test('a native synchronous configure throw is recorded without leaking pending settlement', () async {
    final delegate = _SynchronousDelegate()..failConfigure = true;
    final proxy = RecoverableAudioServicePlatform(
      platform: SystemMediaPlatform.android,
      delegateFactory: (_) => delegate,
    );
    addTearDown(proxy.close);
    await proxy.configure(_configuration);
    expect(proxy.health.status, SystemMediaStatus.restartRequired);
    await proxy.configure(_configuration);
    expect(delegate.configureCount, 1);
    await proxy.close();
    expect(delegate.calls.last, 'stop');
  });

  test(
    'a native synchronous publication throw can republish the latest snapshot',
    () async {
      final delegate = _SynchronousDelegate();
      final proxy = RecoverableAudioServicePlatform(
        platform: SystemMediaPlatform.android,
        delegateFactory: (_) => delegate,
      );
      addTearDown(proxy.close);
      await proxy.configure(_configuration);
      expect(proxy.health.status, SystemMediaStatus.ready);
      delegate.failMetadata = true;
      await proxy.setMediaItem(_item('old'));
      expect(proxy.health.status, SystemMediaStatus.degraded);
      await proxy.setMediaItem(_item('new'));
      delegate.failMetadata = false;
      await proxy.republishLatest();
      expect(proxy.health.status, SystemMediaStatus.ready);
      expect(delegate.metadata.single.id, 'new');
      expect(delegate.configureCount, 1);
    },
  );

  test('a native synchronous final-clear throw is returned by close', () async {
    final delegate = _SynchronousDelegate();
    final proxy = RecoverableAudioServicePlatform(
      platform: SystemMediaPlatform.android,
      delegateFactory: (_) => delegate,
    );
    await proxy.configure(_configuration);
    delegate.failStop = true;
    await expectLater(proxy.close(), throwsStateError);
    expect(proxy.health.status, SystemMediaStatus.closed);
  });

  test(
    'a failed Android configure still completes the unique init boundary',
    () async {
      final rig = _Rig(
        platform: SystemMediaPlatform.android,
        prepare: (_, delegate) {
          delegate.configureHook = () async =>
              throw StateError('binding failed');
        },
      );
      addTearDown(rig.close);

      final first = rig.configure();
      final duplicate = rig.configure();
      expect(identical(first, duplicate), isTrue);
      await first;
      expect(rig.proxy.health.status, SystemMediaStatus.restartRequired);
      expect(rig.proxy.health.canReconnect, isFalse);
      expect(rig.proxy.health.canRepublish, isFalse);
      await rig.proxy.reconnect();
      await rig.proxy.republishLatest();
      await rig.configure();
      expect(rig.delegates, hasLength(1));
      expect(rig.first.configurationCount, 1);
    },
  );

  test(
    'Windows successes remain unconfirmed after full publication and retry',
    () async {
      final rig = _Rig(platform: SystemMediaPlatform.windows);
      addTearDown(rig.close);
      await rig.configure();
      await rig.proxy.setQueue(_queue(['a']));
      await rig.proxy.setMediaItem(_item('a'));
      await rig.proxy.setState(_state());
      await rig.proxy.republishLatest();
      expect(rig.proxy.health.status, SystemMediaStatus.unconfirmed);
      expect(rig.proxy.health.canReconnect, isFalse);
      expect(rig.first.configurationCount, 1);
      expect(rig.delegates, hasLength(1));
    },
  );

  test(
    'Linux reconnect replaces failed delegate and replays the newest snapshot',
    () async {
      final rig = _Rig(
        prepare: (index, delegate) {
          if (index == 0) {
            delegate.configureHook = () async => throw StateError('no bus');
          }
        },
      );
      addTearDown(rig.close);
      final callbacks = _Callbacks();
      rig.proxy.setHandlerCallbacks(callbacks);
      await rig.configure();
      expect(rig.proxy.health.status, SystemMediaStatus.degraded);
      expect(rig.proxy.health.canReconnect, isTrue);

      await rig.proxy.setQueue(_queue(['old']));
      await rig.proxy.setMediaItem(_item('old'));
      await rig.proxy.setState(_state(position: 4));
      await rig.proxy.setQueue(_queue(['new']));
      await rig.proxy.setMediaItem(_item('new'));
      await rig.proxy.setState(_state(position: 30));
      await rig.proxy.reconnect();

      expect(rig.delegates, hasLength(2));
      expect(rig.first.closeCount, 1);
      expect(rig.last.queues.single.queue.single.id, 'new');
      expect(rig.last.metadata.single.mediaItem.id, 'new');
      expect(
        rig.last.states.single.state.updatePosition,
        const Duration(seconds: 30),
      );
      expect(rig.last.calls, [
        'configure',
        'queue:new',
        'metadata:new',
        'state:ready:30',
      ]);
      expect(rig.proxy.health.status, SystemMediaStatus.ready);
      expect(rig.first.installedCallbacks, hasLength(1));
      expect(rig.last.installedCallbacks, hasLength(1));
      await rig.first.installedCallbacks.single.play(const PlayRequest());
      expect(callbacks.plays, 0);
      await rig.last.installedCallbacks.single.play(const PlayRequest());
      expect(callbacks.plays, 1);
    },
  );

  test(
    'concurrent Linux retries share one replacement and configure',
    () async {
      late Completer<void> configuring;
      final rig = _Rig(
        prepare: (index, delegate) {
          if (index == 1) delegate.configureHook = () => configuring.future;
        },
      );
      addTearDown(rig.close);
      configuring = rig.barrier();
      await rig.configure();
      rig.first.reportError(StateError('disconnected'), StackTrace.current);
      final a = rig.proxy.reconnect();
      final b = rig.proxy.reconnect();
      expect(identical(a, b), isTrue);
      await _until(() => rig.delegates.length == 2);
      expect(rig.proxy.health.status, SystemMediaStatus.reconnecting);
      configuring.complete();
      await Future.wait([a, b]);
      expect(rig.last.configurationCount, 1);
      expect(rig.proxy.health.status, SystemMediaStatus.ready);
    },
  );

  test('a timed-out original Android configure may finish without a second configure', () async {
    late Completer<void> configuring;
    final rig = _Rig(
      platform: SystemMediaPlatform.android,
      timeout: const Duration(milliseconds: 15),
      prepare: (_, delegate) {
        delegate.configureHook = () => configuring.future;
      },
    );
    addTearDown(rig.close);
    configuring = rig.barrier();
    await rig.configure();
    expect(rig.proxy.health.status, SystemMediaStatus.restartRequired);
    await rig.proxy.setQueue(_queue(['current']));
    await rig.proxy.setMediaItem(_item('current'));
    await rig.proxy.setState(_state(position: 12));
    await rig.proxy.reconnect();
    expect(rig.first.configurationCount, 1);

    configuring.complete();
    await _until(() => rig.proxy.health.status == SystemMediaStatus.ready);
    expect(rig.first.metadata.single.mediaItem.id, 'current');
    expect(
      rig.first.states.single.state.updatePosition,
      const Duration(seconds: 12),
    );
    expect(rig.first.configurationCount, 1);
  });

  test(
    'late configure rejection is observed and cannot create another attempt',
    () async {
      late Completer<void> configuring;
      final rig = _Rig(
        platform: SystemMediaPlatform.android,
        timeout: const Duration(milliseconds: 15),
        prepare: (_, delegate) {
          delegate.configureHook = () => configuring.future;
        },
      );
      addTearDown(rig.close);
      configuring = rig.barrier();
      await rig.configure();
      configuring.completeError(StateError('late binding failure'));
      await _turn();
      expect(rig.proxy.health.status, SystemMediaStatus.restartRequired);
      await rig.proxy.reconnect();
      expect(rig.delegates, hasLength(1));
    },
  );

  test(
    'same-song old artwork is rejected across clear and a new playback epoch',
    () async {
      final rig = _Rig();
      addTearDown(rig.close);
      await rig.configure();
      rig.proxy.expectMetadata('a', 1);
      await rig.proxy.setMediaItem(_item('a', revision: 1));
      rig.proxy.expectMetadata(null, 2);
      await rig.proxy.setMediaItem(_item('a', revision: 1));
      rig.proxy.expectMetadata('a', 3);
      await rig.proxy.setMediaItem(_item('a', revision: 1));
      await rig.proxy.setMediaItem(_item('a', revision: 3));

      expect(rig.first.metadata, hasLength(2));
      expect(
        rig.first.metadata.map(
          (request) => request
              .mediaItem
              .extras?[RecoverableAudioServicePlatform.metadataRevisionKey],
        ),
        [1, 3],
      );
    },
  );

  test('old queue membership, order and revisions cannot replace the expected queue', () async {
    final rig = _Rig();
    addTearDown(rig.close);
    await rig.configure();
    rig.proxy.expectQueue(['b', 'a'], 5);
    await rig.proxy.setQueue(_queue(['a', 'b'], revision: 5));
    await rig.proxy.setQueue(_queue(['b', 'a'], revision: 4));
    await rig.proxy.setQueue(_queue([]));
    await rig.proxy.setQueue(_queue(['b', 'a'], revision: 5));
    expect(rig.first.queues, hasLength(1));
    expect(rig.first.queues.single.queue.map((item) => item.id), ['b', 'a']);
  });

  test(
    'upstream state backlog is filtered by the synchronous expectation',
    () async {
      final rig = _Rig();
      addTearDown(rig.close);
      await rig.configure();
      final old = DateTime.utc(2026, 12, 4);
      final latest = old.add(const Duration(microseconds: 1));
      rig.proxy.expectPlaybackState(latest);
      await rig.proxy.setState(_state(position: 1, time: old));
      await rig.proxy.setState(_state(position: 9, time: latest));
      expect(rig.first.states, hasLength(1));
      expect(
        rig.first.states.single.state.updatePosition,
        const Duration(seconds: 9),
      );
    },
  );

  test('a blocked old queue cannot publish old metadata after the current track changes', () async {
    final rig = _Rig();
    addTearDown(rig.close);
    await rig.configure();
    final queueBarrier = rig.barrier();
    rig.first.queueHook = (request) async {
      if (request.queue.single.id == 'old') await queueBarrier.future;
    };
    rig.proxy.expectQueue(['old'], 1);
    rig.proxy.expectMetadata('old', 1);
    final queueA = rig.proxy.setQueue(_queue(['old'], revision: 1));
    final metadataA = rig.proxy.setMediaItem(_item('old', revision: 1));
    await _until(() => rig.first.queues.isNotEmpty);

    final latestTime = DateTime.utc(2026, 12, 4, 1);
    rig.proxy.expectQueue(['new'], 2);
    rig.proxy.expectMetadata('new', 2);
    rig.proxy.expectPlaybackState(latestTime);
    final queueB = rig.proxy.setQueue(_queue(['new'], revision: 2));
    final metadataB = rig.proxy.setMediaItem(_item('new', revision: 2));
    final stateB = rig.proxy.setState(_state(position: 15, time: latestTime));
    queueBarrier.complete();
    await Future.wait([queueA, metadataA, queueB, metadataB, stateB]);

    expect(rig.first.metadata.map((item) => item.mediaItem.id), ['new']);
    expect(rig.first.applied, [
      'configure',
      'queue:old',
      'queue:new',
      'metadata:new',
      'state:ready:15',
    ]);
  });

  test(
    'a busy publication coalesces progress ticks to the newest state',
    () async {
      final rig = _Rig();
      addTearDown(rig.close);
      await rig.configure();
      final stateBarrier = rig.barrier();
      rig.first.stateHook = (request) async {
        if (request.state.updatePosition.inSeconds == 1) {
          await stateBarrier.future;
        }
      };
      final first = rig.proxy.setState(_state(position: 1));
      await _until(() => rig.first.states.isNotEmpty);
      final second = rig.proxy.setState(_state(position: 2));
      final third = rig.proxy.setState(_state(position: 3));
      stateBarrier.complete();
      await Future.wait([first, second, third]);
      expect(
        rig.first.states.map(
          (request) => request.state.updatePosition.inSeconds,
        ),
        [1, 3],
      );
      expect(rig.first.maxActiveOperations, 1);
    },
  );

  test(
    'a late upstream stop from old idle cannot clear the newer playing state',
    () async {
      final rig = _Rig();
      addTearDown(rig.close);
      await rig.configure();
      final stateBarrier = rig.barrier();
      rig.first.stateHook = (request) async {
        if (request.state.processingState == AudioProcessingStateMessage.idle) {
          await stateBarrier.future;
        }
      };
      final idle = rig.proxy.setState(_state(idle: true));
      await _until(() => rig.first.states.isNotEmpty);
      final playing = rig.proxy.setState(_state(position: 5));
      await rig.proxy.stopService(const StopServiceRequest());
      stateBarrier.complete();
      await Future.wait([idle, playing]);
      expect(rig.first.stopCount, 0);
      expect(rig.first.states.last.state.playing, isTrue);
      expect(rig.first.applied.last, 'state:ready:5');
    },
  );

  test(
    'an idle clear queued before the worker starts is superseded by resume',
    () async {
      final rig = _Rig();
      addTearDown(rig.close);
      await rig.configure();
      final idle = rig.proxy.setState(_state(idle: true));
      final stop = rig.proxy.stopService(const StopServiceRequest());
      final resume = rig.proxy.setState(_state(position: 5));
      await Future.wait([idle, stop, resume]);
      expect(rig.first.stopCount, 0);
      expect(rig.first.states.single.state.playing, isTrue);
    },
  );

  test(
    'cleared metadata cannot be resurrected by republishing stale artwork',
    () async {
      final rig = _Rig();
      addTearDown(rig.close);
      await rig.configure();
      rig.proxy.expectMetadata('old', 1);
      await rig.proxy.setMediaItem(_item('old', revision: 1));
      rig.proxy.expectMetadata(null, 2);
      final now = DateTime.utc(2026, 12, 4);
      rig.proxy.expectPlaybackState(now);
      await rig.proxy.setState(_state(idle: true, time: now));
      final count = rig.first.metadata.length;
      await rig.proxy.setMediaItem(_item('old', revision: 1));
      await rig.proxy.republishLatest();
      expect(rig.first.metadata.length, count);
      expect(rig.first.applied.last, 'stop');
    },
  );

  test('an unknown artwork error degrades Windows publication without claiming disconnection', () async {
    final rig = _Rig(platform: SystemMediaPlatform.windows);
    addTearDown(rig.close);
    await rig.configure();
    rig.proxy.reportAsyncError(
      StateError('artwork cache failed'),
      StackTrace.current,
    );
    expect(rig.proxy.health.status, SystemMediaStatus.degraded);
    expect(rig.proxy.health.canRepublish, isTrue);
    expect(rig.proxy.health.canReconnect, isFalse);
    await rig.proxy.republishLatest();
    expect(rig.proxy.health.status, SystemMediaStatus.unconfirmed);
    expect(rig.first.configurationCount, 1);
  });

  test('a known Windows native failure requires restart and cannot be downgraded by artwork errors', () async {
    final rig = _Rig(platform: SystemMediaPlatform.windows);
    addTearDown(rig.close);
    await rig.configure();
    rig.first.reportError(StateError('SMTC unavailable'), StackTrace.current);
    expect(rig.proxy.health.status, SystemMediaStatus.restartRequired);
    rig.proxy.reportAsyncError(
      StateError('artwork failed'),
      StackTrace.current,
    );
    await rig.proxy.republishLatest();
    await rig.proxy.reconnect();
    expect(rig.proxy.health.status, SystemMediaStatus.restartRequired);
    expect(rig.first.configurationCount, 1);
    expect(rig.delegates, hasLength(1));
  });

  test('a native publication failure suspends retries until the user requests republish', () async {
    final rig = _Rig(platform: SystemMediaPlatform.android);
    addTearDown(rig.close);
    await rig.configure();
    rig.first.metadataHook = (_) async =>
        throw StateError('temporary publish failure');
    await rig.proxy.setMediaItem(_item('old'));
    expect(rig.proxy.health.status, SystemMediaStatus.degraded);
    expect(rig.proxy.health.canRepublish, isTrue);
    await rig.proxy.setMediaItem(_item('new'));
    await rig.proxy.setState(_state(position: 8));
    expect(rig.first.metadata, hasLength(1));
    rig.first.metadataHook = null;
    await rig.proxy.republishLatest();
    expect(rig.first.metadata.last.mediaItem.id, 'new');
    expect(
      rig.first.states.last.state.updatePosition,
      const Duration(seconds: 8),
    );
    expect(rig.proxy.health.status, SystemMediaStatus.ready);
    expect(rig.first.configurationCount, 1);
  });

  test(
    'MissingPlugin during publication is a restart boundary on Android',
    () async {
      final rig = _Rig(platform: SystemMediaPlatform.android);
      addTearDown(rig.close);
      await rig.configure();
      rig.first.metadataHook = (_) async =>
          throw MissingPluginException('not registered');
      await rig.proxy.setMediaItem(_item('a'));
      expect(rig.proxy.health.status, SystemMediaStatus.restartRequired);
      expect(rig.proxy.health.canRepublish, isFalse);
      await rig.proxy.republishLatest();
      expect(rig.first.metadata, hasLength(1));
    },
  );

  test('a delegate callback failure during configure cannot be hidden by configure success', () async {
    final rig = _Rig(
      prepare: (_, delegate) {
        delegate.configureHook = () async {
          delegate.reportError(
            StateError('bus signal failed'),
            StackTrace.current,
          );
        };
      },
    );
    addTearDown(rig.close);
    await rig.configure();
    expect(rig.proxy.health.status, SystemMediaStatus.degraded);
    expect(rig.proxy.health.canReconnect, isTrue);
  });

  test('an unexpected init failure revokes a still-pending configure result and controls', () async {
    late Completer<void> configuring;
    final rig = _Rig(
      prepare: (_, delegate) {
        delegate.configureHook = () => configuring.future;
      },
    );
    addTearDown(rig.close);
    configuring = rig.barrier();
    final callbacks = _Callbacks();
    rig.proxy.setHandlerCallbacks(callbacks);
    final initialization = rig.configure();
    await _until(() => rig.first.configurationCount == 1);
    rig.proxy.reportInitializationFailure(
      StateError('observer initialization failed'),
      StackTrace.current,
    );
    configuring.complete();
    await initialization;
    await rig.first.installedCallbacks.single.play(const PlayRequest());
    expect(rig.proxy.health.status, SystemMediaStatus.restartRequired);
    expect(callbacks.plays, 0);
    await rig.proxy.reconnect();
    expect(rig.delegates, hasLength(1));
  });

  test(
    'a retired Linux delegate cannot poison the replacement health',
    () async {
      final rig = _Rig();
      addTearDown(rig.close);
      await rig.configure();
      await rig.proxy.reconnect();
      rig.first.reportError(
        StateError('old connection failed late'),
        StackTrace.current,
      );
      expect(rig.proxy.health.status, SystemMediaStatus.ready);
    },
  );

  test(
    'reconnect waits for a complete expected snapshot before reporting ready',
    () async {
      final rig = _Rig();
      addTearDown(rig.close);
      await rig.configure();
      rig.proxy.expectQueue(['a'], 2);
      rig.proxy.expectMetadata('a', 2);
      final time = DateTime.utc(2026, 12, 4);
      rig.proxy.expectPlaybackState(time);
      await rig.proxy.reconnect();
      expect(rig.proxy.health.status, SystemMediaStatus.reconnecting);
      await rig.proxy.setState(_state(time: time));
      expect(rig.last.states, isEmpty);
      await rig.proxy.setQueue(_queue(['a'], revision: 2));
      expect(rig.proxy.health.status, SystemMediaStatus.reconnecting);
      await rig.proxy.setMediaItem(_item('a', revision: 2));
      expect(rig.last.states, hasLength(1));
      expect(rig.proxy.health.status, SystemMediaStatus.ready);
    },
  );

  test(
    'ancillary requests share the serial native publication boundary',
    () async {
      final rig = _Rig();
      addTearDown(rig.close);
      await rig.configure();
      final stateBarrier = rig.barrier();
      rig.first.stateHook = (_) => stateBarrier.future;
      final state = rig.proxy.setState(_state(position: 1));
      await _until(() => rig.first.states.isNotEmpty);
      final buttons = rig.proxy.androidForceEnableMediaButtons(
        const AndroidForceEnableMediaButtonsRequest(),
      );
      final children = rig.proxy.notifyChildrenChanged(
        const NotifyChildrenChangedRequest(parentMediaId: 'root'),
      );
      stateBarrier.complete();
      await Future.wait([state, buttons, children]);
      expect(rig.first.maxActiveOperations, 1);
      expect(rig.first.calls, containsAll(['buttons', 'children']));
    },
  );

  test('an idle stop waiting behind a side call is revalidated at native execution', () async {
    final rig = _Rig();
    addTearDown(rig.close);
    await rig.configure();
    await rig.proxy.setState(_state(idle: true));
    final stopsBefore = rig.first.stopCount;
    final childBarrier = rig.barrier();
    rig.first.childrenHook = () => childBarrier.future;
    final children = rig.proxy.notifyChildrenChanged(
      const NotifyChildrenChangedRequest(parentMediaId: 'root'),
    );
    await _until(() => rig.first.calls.contains('children'));
    final stop = rig.proxy.stopService(const StopServiceRequest());
    await _turn();
    final resume = rig.proxy.setState(_state(position: 40));
    childBarrier.complete();
    await Future.wait([children, stop, resume]);
    expect(rig.first.stopCount, stopsBefore);
    expect(rig.first.states.last.state.playing, isTrue);
    expect(rig.first.applied.last, 'state:ready:40');
    expect(rig.first.maxActiveOperations, 1);
  });

  test('metadata waiting behind a side call cannot publish a revoked artwork epoch', () async {
    final rig = _Rig();
    addTearDown(rig.close);
    await rig.configure();
    final childBarrier = rig.barrier();
    rig.first.childrenHook = () => childBarrier.future;
    final children = rig.proxy.notifyChildrenChanged(
      const NotifyChildrenChangedRequest(parentMediaId: 'root'),
    );
    await _until(() => rig.first.calls.contains('children'));
    rig.proxy.expectMetadata('old', 1);
    final old = rig.proxy.setMediaItem(_item('old', revision: 1));
    await _turn();
    rig.proxy.expectMetadata('new', 2);
    final current = rig.proxy.setMediaItem(_item('new', revision: 2));
    childBarrier.complete();
    await Future.wait([children, old, current]);
    expect(rig.first.metadata.map((request) => request.mediaItem.id), ['new']);
    expect(rig.first.maxActiveOperations, 1);
  });

  test('a revoked state waiting behind a side call cannot reach the native delegate', () async {
    final rig = _Rig();
    addTearDown(rig.close);
    await rig.configure();
    final childBarrier = rig.barrier();
    rig.first.childrenHook = () => childBarrier.future;
    final children = rig.proxy.notifyChildrenChanged(
      const NotifyChildrenChangedRequest(parentMediaId: 'root'),
    );
    await _until(() => rig.first.calls.contains('children'));
    final oldTime = DateTime.utc(2026, 12, 4);
    final newTime = oldTime.add(const Duration(microseconds: 1));
    rig.proxy.expectPlaybackState(oldTime);
    final old = rig.proxy.setState(_state(idle: true, time: oldTime));
    await _turn();
    rig.proxy.expectPlaybackState(newTime);
    final current = rig.proxy.setState(_state(position: 41, time: newTime));
    childBarrier.complete();
    await Future.wait([children, old, current]);
    expect(rig.first.states, hasLength(1));
    expect(
      rig.first.states.single.state.updatePosition,
      const Duration(seconds: 41),
    );
    expect(rig.first.stopCount, 0);
    expect(rig.first.maxActiveOperations, 1);
  });

  test('close waits for the actual native configure and revokes controls immediately', () async {
    late Completer<void> configuring;
    final rig = _Rig(
      prepare: (_, delegate) {
        delegate.configureHook = () => configuring.future;
      },
    );
    addTearDown(rig.close);
    configuring = rig.barrier();
    final callbacks = _Callbacks();
    final statuses = <SystemMediaStatus>[];
    final subscription = rig.proxy.healthChanges.listen(
      (health) => statuses.add(health.status),
    );
    addTearDown(subscription.cancel);
    rig.proxy.setHandlerCallbacks(callbacks);
    final initialization = rig.configure();
    await _until(() => rig.first.configurationCount == 1);
    var closed = false;
    final closing = rig.proxy.close().then((_) => closed = true);
    await rig.first.installedCallbacks.single.play(const PlayRequest());
    await _turn();
    expect(callbacks.plays, 0);
    expect(closed, isFalse);
    configuring.complete();
    await Future.wait([initialization, closing]);
    expect(rig.first.applied, ['configure', 'state:idle:0', 'stop', 'close']);
    expect(rig.proxy.health.status, SystemMediaStatus.closed);
    expect(statuses.last, SystemMediaStatus.closed);
    expect(statuses, isNot(contains(SystemMediaStatus.ready)));
  });

  test('close waits beyond publication timeout and clears after the late playing write', () async {
    final rig = _Rig(timeout: const Duration(milliseconds: 15));
    addTearDown(rig.close);
    await rig.configure();
    final stateBarrier = rig.barrier();
    rig.first.stateHook = (request) async {
      if (request.state.playing) await stateBarrier.future;
    };
    await rig.proxy.setState(_state(position: 20));
    expect(rig.proxy.health.status, SystemMediaStatus.degraded);
    expect(rig.proxy.health.canRepublish, isFalse);
    var closed = false;
    final closing = rig.proxy.close().then((_) => closed = true);
    await _turn();
    expect(closed, isFalse);
    expect(rig.first.closeCount, 0);
    stateBarrier.complete();
    await closing;
    expect(rig.first.applied, [
      'configure',
      'state:ready:20',
      'state:idle:0',
      'stop',
      'close',
    ]);
  });

  test(
    'close is idempotent and no late publication can reach the delegate',
    () async {
      final rig = _Rig();
      await rig.configure();
      final first = rig.proxy.close();
      final second = rig.proxy.close();
      expect(identical(first, second), isTrue);
      await first;
      final count = rig.first.calls.length;
      rig.proxy.expectMetadata('late', 9);
      await rig.proxy.setMediaItem(_item('late', revision: 9));
      await rig.proxy.setQueue(_queue(['late']));
      await rig.proxy.setState(_state());
      await rig.proxy.stopService(const StopServiceRequest());
      await rig.proxy.reconnect();
      await rig.proxy.republishLatest();
      rig.proxy.reportAsyncError(StateError('late'), StackTrace.current);
      expect(rig.first.calls.length, count);
      expect(rig.first.closeCount, 1);
      expect(rig.proxy.health.status, SystemMediaStatus.closed);
    },
  );

  test('release errors are returned even when the final idle publication succeeded', () async {
    final rig = _Rig();
    await rig.configure();
    rig.first.closeHook = () async => throw StateError('release failed');
    await expectLater(rig.proxy.close(), throwsStateError);
    expect(rig.first.stopCount, 1);
    expect(rig.proxy.health.status, SystemMediaStatus.closed);
  });

  test(
    'without a platform close a failed final clear is reported to the owner',
    () async {
      final rig = _Rig(nativeClose: false);
      await rig.configure();
      rig.first.stopHook = () async => throw StateError('clear failed');
      await expectLater(rig.proxy.close(), throwsStateError);
      expect(rig.proxy.health.status, SystemMediaStatus.closed);
    },
  );
}
