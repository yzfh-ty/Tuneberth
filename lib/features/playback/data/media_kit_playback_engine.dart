import 'dart:async';
import 'dart:math' as math;

import 'package:media_kit/media_kit.dart';

import '../domain/crossfade_control.dart';
import '../domain/playback_engine.dart';
import '../domain/equalizer_settings.dart';
import '../domain/playback_source.dart';
import '../domain/playback_transition.dart';
import '../domain/replay_gain_settings.dart';
import 'mpv_equalizer_backend.dart';
import 'mpv_replay_gain_backend.dart';
import 'mpv_successor_event_client.dart';
import 'playback_http_source_bridge.dart';

/// Cross-platform audio [PlaybackEngine] powered by `media_kit` / libmpv.
///
/// Forwards [PlaybackSource.headers] (such as 115's bound `User-Agent`) to the
/// underlying media stream and supports HTTP Range seeking and audio output
/// device selection on desktop platforms.
class MediaKitPlaybackEngine implements CrossfadeDeck {
  MediaKitPlaybackEngine({
    Player? player,
    NativeSuccessorEventClient? successorClient,
    this.httpSourceBridge,
    this.resolveHttpSource,
    this.httpSessionEpoch,
  }) : _player = player ?? _createPlayer(),
       _nativeEvents = successorClient {
    _listenNativeEvents();
    _subscriptions = [
      _player.stream.playing.listen((playing) {
        if (_disposed || _nativeEventsActive || _currentTrackId == null) return;
        if (playing) {
          _emit(
            _lastState.copyWith(
              status: PlaybackStatus.playing,
              clearErrorMessage: true,
            ),
          );
        } else if (_lastState.status == PlaybackStatus.playing) {
          _emit(_lastState.copyWith(status: PlaybackStatus.paused));
        }
      }),
      _player.stream.buffering.listen((buffering) {
        if (_disposed || _nativeEventsActive || _currentTrackId == null) return;
        if (buffering && _lastState.status != PlaybackStatus.playing) {
          _emit(_lastState.copyWith(status: PlaybackStatus.loading));
        }
      }),
      _player.stream.position.listen((position) {
        if (_disposed || _nativeEventsActive || _currentTrackId == null) return;
        _emit(_lastState.copyWith(position: position));
      }),
      _player.stream.duration.listen((duration) {
        if (_disposed || _nativeEventsActive || _currentTrackId == null) return;
        if (duration > Duration.zero) {
          _emit(_lastState.copyWith(duration: duration));
        }
      }),
      _player.stream.completed.listen((completed) {
        if (_disposed ||
            _nativeEventsActive ||
            !completed ||
            _currentTrackId == null) {
          return;
        }
        _emit(_lastState.copyWith(status: PlaybackStatus.completed));
      }),
      _player.stream.error.listen((message) {
        if (_disposed ||
            _nativeEventsActive ||
            _currentTrackId == null ||
            message.trim().isEmpty) {
          return;
        }
        _emit(
          _lastState.copyWith(
            status: PlaybackStatus.error,
            errorMessage: message.trim(),
          ),
        );
      }),
      _player.stream.log.listen((event) {
        if (_disposed) return;
        if (event.prefix == 'af' &&
            (event.level == 'error' || event.level == 'fatal') &&
            [
              MpvEqualizerBackend.filterLabel,
              MpvEqualizerBackend.formatFilterLabel,
            ].any((label) => event.text.contains('Disabling filter $label '))) {
          _nativeEqualizer?.reportProcessingFailure();
        }
      }),
    ];
  }

  static bool _mediaKitInitialized = false;

  static void ensureInitialized() {
    if (!_mediaKitInitialized) {
      MediaKit.ensureInitialized();
      _mediaKitInitialized = true;
    }
  }

  static Player _createPlayer() {
    ensureInitialized();
    return Player(
      configuration: const PlayerConfiguration(title: 'Tuneberth', osc: false),
    );
  }

  final Player _player;
  // Owned by this engine. Each occurrence gets a unique, revocable transport
  // URI, so mpv prefetch never relies on media_kit's URI-global header cache.
  final PlaybackHttpSourceBridge? httpSourceBridge;
  final Future<PlaybackSource> Function(PlaybackSource, bool)?
  resolveHttpSource;
  final int Function()? httpSessionEpoch;
  final _httpSources = Map<Object, PlaybackHttpSourceLease>.identity();
  MpvReplayGainBackend? _nativeReplayGain;
  AudioReplayGainBackend get replayGainBackend =>
      _nativeReplayGain ??= MpvReplayGainBackend.fromPlayer(_player);
  MpvEqualizerBackend? _nativeEqualizer;
  AudioEqualizerBackend get equalizerBackend =>
      _nativeEqualizer ??= MpvEqualizerBackend.fromPlayer(
        _player,
        applyPreampDb: (value) async {
          _equalizerPreampDb = value;
          await _applyVolume();
        },
        readPreampDb: () async {
          await _awaitConfirmedVolume();
          return _equalizerPreampDb;
        },
      );
  final _controller = StreamController<PlaybackState>.broadcast();
  final _transitions = StreamController<PlaybackTransition>.broadcast(
    sync: true,
  );
  final _retiredOccurrences = StreamController<PlaybackOccurrence>.broadcast(
    sync: true,
  );
  // Independent of logical slots/tombstones: those can disappear before mpv
  // has joined demuxer threads. Only END_FILE proves an admitted reader ended.
  final _nativeReaders = <int, _NativeReader>{};
  final _nativeStartedIds = <int>{};
  final _endedNativeIds = <int>{};
  final _confirmedRetiredIds = <int>{};
  final _unconfirmedFdOccurrences = Set<Object>.identity();
  bool _prefetchSuppressed = false;
  int _fdOpenInProgress = 0;
  NativeSuccessorEventClient? _nativeEvents;
  Future<void>? _nativeInitialization;
  StreamSubscription<NativePlaybackEvent>? _nativeEventSubscription;
  Future<void> _successorOperations = Future.value();
  PlaybackOccurrence? _occurrence;
  PlaybackSource? _currentSource;
  _NativeSuccessor? _candidate;
  _NativeSuccessor? _appending;
  final _nativeSlots = <int, PlaybackOccurrence>{};
  final _retiredNativeIds = <int>{};
  final _deferredNativeEvents = <NativePlaybackEvent>[];
  Set<int> _primaryBaseline = {};
  int? _currentNativeId;
  int? _loadedNativeId;
  bool _nativeEventsActive = false;
  bool _nativeEventsFailed = false;
  bool _openingPrimary = false;
  ({PlaybackOccurrence occurrence, PlaybackSource source, int generation})?
  _openingSource;
  bool? _nativePaused;
  bool? _nativeBuffering;
  bool _nativeCompleted = false;
  late final List<StreamSubscription<Object?>> _subscriptions;

  String? _currentTrackId;
  int _operationGeneration = 0;
  // Pause must invalidate delayed resumes without cancelling a source load.
  // A later play is a distinct intent even if the media has not changed.
  int _playRequestGeneration = 0;
  double _volume = 0.7;
  double _playbackRate = 1;
  bool _playbackRateConfirmed = true;
  Future<void> _playbackRateOperations = Future.value();
  double _equalizerPreampDb = 0;
  bool _muted = false;
  double _transitionGain = 1;
  bool _verifyTransitionGain = false;
  bool _transitionGainConfirmed = true;
  int _volumeRevision = 0;
  Future<void> _volumeOperations = Future.value();
  bool _disposed = false;
  Future<void>? _disposal;
  bool _httpSourceInvalidated = false;
  static const _httpSessionChangedMessage = '账号状态已改变，请重新选择曲目';
  PlaybackState _lastState = const PlaybackState(status: PlaybackStatus.idle);

  @override
  Stream<PlaybackState> get states => _controller.stream;

  @override
  PlaybackState get lastPlaybackState => _lastState;

  @override
  bool get transitionGainConfirmed => _transitionGainConfirmed;

  @override
  Stream<PlaybackTransition> get transitions => _transitions.stream;

  @override
  Stream<PlaybackOccurrence> get retiredOccurrences =>
      _retiredOccurrences.stream;

  @override
  PlaybackOccurrence? get currentOccurrence => _occurrence;

  @override
  SuccessorCapability get successorCapability => SuccessorCapability(
    nativeAvailable:
        _nativeEvents != null &&
        _nativeEventsActive &&
        !_nativeEventsFailed &&
        _unconfirmedFdOccurrences.isEmpty &&
        !_disposed,
    supportsHttpSources: httpSourceBridge != null,
    supportsFileDescriptors: _nativeEvents is NativePrefetchControl,
    unavailableReason: '原生排队需要可用的事件客户端；文档描述符需独立生命周期确认',
  );

  static bool _isHttpSource(PlaybackSource source) =>
      source.uri.isScheme('http') || source.uri.isScheme('https');

  static bool _isFdSource(PlaybackSource source) => source.uri.isScheme('fd');

  bool _canUseNativeEvents(PlaybackSource source) =>
      ((source.uri.isScheme('file') || _isFdSource(source)) &&
          source.headers.isEmpty &&
          source.expiresAt == null) ||
      (_isHttpSource(source) && httpSourceBridge != null);

  Future<Media> _mediaForSource(
    PlaybackSource source,
    PlaybackOccurrence occurrence, {
    required int generation,
    required int? epoch,
    Duration position = Duration.zero,
  }) async {
    if (_isHttpSource(source) && httpSourceBridge != null) {
      final resolve = resolveHttpSource;
      final lease = await httpSourceBridge!.open(
        source,
        resolveSource: resolve == null
            ? null
            : (forceRefresh) => resolve(source, forceRefresh),
        isCurrent: () =>
            !_disposed &&
            generation == _operationGeneration &&
            epoch == httpSessionEpoch?.call(),
      );
      _httpSources[occurrence.token] = lease;
      return Media(
        lease.uri.toString(),
        httpHeaders: const {},
        start: position > Duration.zero ? position : null,
      );
    }
    return Media(
      source.uri.isScheme('file')
          ? source.uri.toFilePath()
          : source.uri.toString(),
      httpHeaders: source.headers.isEmpty ? null : source.headers,
      start: position > Duration.zero ? position : null,
    );
  }

  Future<void> _releaseHttpSource(PlaybackOccurrence occurrence) async {
    await _httpSources.remove(occurrence.token)?.close();
  }

  Future<void> _releaseOtherHttpSources([PlaybackOccurrence? keep]) async {
    final expired = _httpSources.keys
        .where((token) => !identical(token, keep?.token))
        .toList();
    await Future.wait([
      for (final token in expired) _httpSources.remove(token)!.close(),
    ]);
  }

  /// Session invalidation revokes idle and active requests immediately as well
  /// as candidates. A server waiting for upstream data must not survive logout.
  Future<void> invalidateHttpSources() async {
    final cancelling = cancelPreparedNext();
    final closing = _releaseOtherHttpSources();
    if (_currentSource case final source? when _isHttpSource(source)) {
      _httpSourceInvalidated = true;
      _playRequestGeneration++;
      _nativeFailure(_httpSessionChangedMessage);
      if (!_nativeEventsActive && !_disposed) await _player.pause();
    }
    await Future.wait([cancelling, closing]);
  }

  void _listenNativeEvents() {
    final events = _nativeEvents;
    if (events != null && _nativeEventSubscription == null) {
      _nativeEventSubscription = events.events.listen((event) {
        try {
          _handleNativeEvent(event);
        } catch (_) {
          // A synchronous stream listener reports thrown errors to its Zone,
          // not to the native drain loop. Remove this client's admission hook
          // as part of failure recovery so ordinary playback can load again.
          _nativeEventsFailed = true;
          _nativeFailure('原生播放事件中断，请重新播放');
          unawaited(events.close().catchError((Object _) {}));
        }
      });
    }
  }

  Future<T> _serializeSuccessor<T>(Future<T> Function() action) {
    final operation = _successorOperations.then((_) => action());
    _successorOperations = operation.then<void>((_) {}, onError: (Object _) {});
    return operation;
  }

  void _suppressPrefetchForFd() {
    final control = _nativeEvents;
    if (_nativeEventsFailed || control is! NativePrefetchControl) {
      throw UnsupportedError('文档音源的原生资源生命周期暂不可确认');
    }
    // Verify every admission, including replacements while an older FD lives.
    (control as NativePrefetchControl).setPrefetchEnabled(false);
    _prefetchSuppressed = true;
  }

  void _rememberReader(
    int id,
    PlaybackOccurrence occurrence,
    PlaybackSource source,
  ) {
    _unconfirmedFdOccurrences.remove(occurrence.token);
    if (_confirmedRetiredIds.contains(id)) return;
    if (_endedNativeIds.contains(id)) {
      _recordBoundedId(_confirmedRetiredIds, id);
      _retiredOccurrences.add(occurrence);
      _restorePrefetchIfSafe();
      return;
    }
    _nativeReaders.putIfAbsent(
      id,
      () => _NativeReader(
        occurrence,
        isFd: _isFdSource(source),
        withoutPrefetch: _prefetchSuppressed,
      ),
    );
  }

  void _confirmReaderRetired(int id) {
    final reader = _nativeReaders.remove(id);
    _nativeStartedIds.remove(id);
    if (reader == null) return;
    _recordBoundedId(_confirmedRetiredIds, id);
    _retiredOccurrences.add(reader.occurrence);
    _restorePrefetchIfSafe();
  }

  static void _recordBoundedId(Set<int> ids, int id) {
    ids.add(id);
    if (ids.length > 128) ids.remove(ids.first);
  }

  void _restorePrefetchIfSafe() {
    if (!_prefetchSuppressed ||
        _disposed ||
        _nativeEventsFailed ||
        _fdOpenInProgress != 0 ||
        _unconfirmedFdOccurrences.isNotEmpty ||
        _nativeReaders.values.any((reader) => reader.isFd)) {
      return;
    }
    final control = _nativeEvents;
    if (control is NativePrefetchControl) {
      try {
        (control as NativePrefetchControl).setPrefetchEnabled(true);
        _prefetchSuppressed = false;
      } catch (_) {
        // Keeping prefetch disabled affects readiness, never resource safety.
      }
    }
  }

  void _confirmRemovedReader(int id) {
    final client = _nativeEvents;
    if (client == null || _nativeEventsFailed) return;
    // Drain queued START_FILE/hooks before claiming an entry was never opened.
    // A remove acknowledgement alone does not join any existing opener.
    client.drain();
    final reader = _nativeReaders[id];
    if (_nativeEventsFailed ||
        reader == null ||
        !reader.withoutPrefetch ||
        _nativeStartedIds.contains(id) ||
        client.playingEntryId == id ||
        client.readPlaylistEntryIds().contains(id)) {
      return;
    }
    _confirmReaderRetired(id);
  }

  bool _isCandidateCurrent(_NativeSuccessor candidate) =>
      !_disposed &&
      identical(_candidate, candidate) &&
      candidate.generation == _operationGeneration &&
      identical(_occurrence?.token, candidate.plan.fromOccurrence.token);

  @override
  Future<PreparedSuccessor> prepareNext(SuccessorPlan plan) {
    if (plan.strategy != SuccessorTransitionStrategy.nativeQueue ||
        !successorCapability.supportsSource(plan.source) ||
        !identical(_occurrence?.token, plan.fromOccurrence.token) ||
        identical(plan.fromOccurrence.token, plan.toOccurrence.token) ||
        plan.toOccurrence.trackId != plan.source.trackId) {
      return Future.error(StateError('下一首来源或播放身份不支持提前排队'));
    }
    final cancelling = cancelPreparedNext();
    final sourceEpoch = httpSessionEpoch?.call();
    final candidate = _NativeSuccessor(plan, _operationGeneration);
    _candidate = candidate;
    return _serializeSuccessor(() async {
      await cancelling;
      if (!_isCandidateCurrent(candidate)) throw StateError('下一首计划已失效');
      final client = _nativeEvents!;
      final before = client.readPlaylistEntryIds();
      if (before.length != 1 || before.single != _currentNativeId) {
        throw StateError('原生队列尚未完成清理');
      }
      candidate.baseline = before.toSet();
      _appending = candidate;
      final isFd = _isFdSource(plan.source);
      if (isFd) _fdOpenInProgress++;
      try {
        if (isFd) _suppressPrefetchForFd();
        final media = await _mediaForSource(
          plan.source,
          plan.toOccurrence,
          generation: candidate.generation,
          epoch: sourceEpoch,
        );
        if (!_isCandidateCurrent(candidate)) {
          await _releaseHttpSource(plan.toOccurrence);
          throw StateError('下一首计划已失效');
        }
        candidate.handedToNative = true;
        if (isFd) _unconfirmedFdOccurrences.add(plan.toOccurrence.token);
        await _player.add(media);
        _adoptAppendedCandidate(candidate);
        if ((!_isCandidateCurrent(candidate) && !candidate.committed) ||
            candidate.nativeId == null) {
          await _removeNativeCandidate(candidate);
          throw StateError('下一首计划已失效或原生排队未确认');
        }
        client.drain();
        _replayDeferredEvents();
        return PreparedSuccessor(
          planToken: plan.planToken,
          level: SuccessorPreparationLevel.nativeQueued,
        );
      } catch (_) {
        // A failed append can still have installed a native entry. Keep the
        // normal candidate cleanup path and revoke its transport immediately.
        await _releaseHttpSource(plan.toOccurrence);
        if (identical(_candidate, candidate)) _candidate = null;
        if (candidate.nativeId == null) _adoptAppendedCandidate(candidate);
        await _removeNativeCandidate(candidate);
        if (!candidate.handedToNative && _isFdSource(plan.source)) {
          _retiredOccurrences.add(plan.toOccurrence);
        }
        rethrow;
      } finally {
        if (isFd) _fdOpenInProgress--;
        _restorePrefetchIfSafe();
        if (identical(_appending, candidate)) _appending = null;
      }
    });
  }

  void _adoptAppendedCandidate(_NativeSuccessor candidate) {
    if (candidate.nativeId != null) return;
    final ids = _nativeEvents!.readPlaylistEntryIds();
    final added = ids.where((id) => !candidate.baseline.contains(id)).toList();
    if (ids.length > 2 || added.length != 1) return;
    candidate.nativeId = added.single;
    _nativeSlots[added.single] = candidate.plan.toOccurrence;
    _rememberReader(
      added.single,
      candidate.plan.toOccurrence,
      candidate.plan.source,
    );
  }

  @override
  Future<void> cancelPreparedNext([Object? planToken]) {
    // Commit an already-confirmed switch before a caller edits the old queue.
    _nativeEvents?.drain();
    final candidate = _candidate;
    if (candidate == null ||
        (planToken != null &&
            !identical(planToken, candidate.plan.planToken))) {
      return Future.value();
    }
    _candidate = null; // synchronous invalidation, including append waiters.
    final closingTransport = _releaseHttpSource(candidate.plan.toOccurrence);
    if (identical(_appending, candidate)) _adoptAppendedCandidate(candidate);
    final id = candidate.nativeId;
    if (id != null && _nativeEvents?.playingEntryId == id) {
      // FILE_LOADED has not committed this occurrence. Prevent any cancelled
      // loading source from becoming audible while async removal is pending.
      _nativeEvents!.setPaused(true);
    }
    return Future.wait([
      closingTransport,
      _serializeSuccessor(() => _removeNativeCandidate(candidate)),
    ]).then<void>((_) {});
  }

  Future<void> _removeNativeCandidate(_NativeSuccessor candidate) async {
    final client = _nativeEvents;
    if (client == null || candidate.nativeId == null) return;
    final ids = client.readPlaylistEntryIds();
    final index = ids.indexOf(candidate.nativeId!);
    if (index < 0) {
      _confirmRemovedReader(candidate.nativeId!);
      return;
    }
    if (client.playingEntryId == candidate.nativeId) {
      client.setPaused(true);
      await _player.stop();
      if (!_disposed && candidate.generation == _operationGeneration) {
        _nativeFailure('下一首准备已取消，请重新播放');
      }
    } else {
      await _player.remove(index);
    }
    _retireNativeId(candidate.nativeId!);
    _confirmRemovedReader(candidate.nativeId!);
  }

  void _retireNativeId(int id) {
    _nativeSlots.remove(id);
    _retiredNativeIds.add(id);
    if (_retiredNativeIds.length > 64) {
      _retiredNativeIds.remove(_retiredNativeIds.first);
    }
  }

  void _bindOpeningPrimary() {
    final opening = _openingSource;
    if (!_openingPrimary || opening == null) return;
    final ids = _nativeEvents!.readPlaylistEntryIds();
    if (ids.length == 1 && !_primaryBaseline.contains(ids.single)) {
      _rememberReader(ids.single, opening.occurrence, opening.source);
      if (opening.generation == _operationGeneration) {
        _currentNativeId = ids.single;
        _nativeSlots[ids.single] = opening.occurrence;
      }
    }
  }

  void _replayDeferredEvents() {
    final pending = List<NativePlaybackEvent>.of(_deferredNativeEvents);
    _deferredNativeEvents.clear();
    for (final event in pending) {
      _handleNativeEvent(event);
    }
  }

  void _nativeFailure(String message) {
    _candidate = null;
    try {
      _nativeEvents?.setPaused(true);
    } catch (_) {}
    if (!_disposed && _currentTrackId != null) {
      _emit(
        _lastState.copyWith(
          status: PlaybackStatus.error,
          errorMessage: message,
        ),
      );
    }
  }

  void _handleNativeEvent(NativePlaybackEvent event) {
    final client = _nativeEvents;
    if (client == null) return;
    final eventId = event.entryId;
    if (eventId != null &&
        (event.kind == NativePlaybackEventKind.started ||
            event.kind == NativePlaybackEventKind.loadGate)) {
      // Mark before continuing a hook: destroying its client also releases it.
      _nativeStartedIds.add(eventId);
    }
    if (event.kind == NativePlaybackEventKind.ended && eventId != null) {
      // END_FILE follows uninit_demuxer and its reader-thread join. This also
      // handles old slots after load/stop removed their logical identity.
      _recordBoundedId(_endedNativeIds, eventId);
      _confirmReaderRetired(eventId);
    }
    if (event.kind == NativePlaybackEventKind.loadGate) {
      if (!_nativeEventsActive || _disposed) {
        client.continueLoad(event.hookId!, allowed: !_disposed);
        return;
      }
      _bindOpeningPrimary();
      final appending = _appending;
      if (appending != null) _adoptAppendedCandidate(appending);
      final id = event.entryId;
      final candidate = _candidate;
      final allowed =
          id != null &&
          (id == _currentNativeId ||
              (candidate != null &&
                  candidate.nativeId == id &&
                  _isCandidateCurrent(candidate)));
      client.continueLoad(event.hookId!, allowed: allowed);
      if (!allowed) _nativeFailure('已阻止失效的下一首开始播放');
      return;
    }
    if (_disposed || !_nativeEventsActive) return;
    if (event.kind == NativePlaybackEventKind.failure) {
      _nativeEventsFailed = true;
      _nativeFailure('原生播放事件中断，请重新播放');
      return;
    }
    final id = event.entryId;
    if (id == null || _retiredNativeIds.contains(id)) return;
    // Native START_FILE can beat the Future returned by open/add. Bind from
    // mpv's current playlist before classifying it as an unknown occurrence.
    _bindOpeningPrimary();
    final appending = _appending;
    if (appending != null) _adoptAppendedCandidate(appending);
    if (!_nativeSlots.containsKey(id)) {
      if (_openingPrimary || _appending != null) {
        if (_deferredNativeEvents.length < 32) _deferredNativeEvents.add(event);
      }
      return;
    }
    switch (event.kind) {
      case NativePlaybackEventKind.started:
        // A start deferred before the playlist entry became visible can be
        // replayed after its FILE_LOADED already committed. It must not erase
        // the loaded identity or the confirmed transport observations.
        if (_loadedNativeId == id ||
            (id != _currentNativeId && _candidate?.nativeId != id)) {
          return;
        }
        _loadedNativeId = null;
        _nativePaused = null;
        _nativeBuffering = null;
      case NativePlaybackEventKind.loaded:
        if (client.playingEntryId != id) return;
        _loadedNativeId = id;
        _nativeCompleted = false;
        final candidate = _candidate;
        if (candidate != null &&
            candidate.nativeId == id &&
            _isCandidateCurrent(candidate)) {
          final outgoingId = _currentNativeId;
          final outgoingPosition = _lastState.position;
          candidate.committed = true;
          _candidate = null;
          _occurrence = candidate.plan.toOccurrence;
          _currentSource = candidate.plan.source;
          _currentNativeId = id;
          _currentTrackId = _occurrence!.trackId;
          final incoming = PlaybackState(
            status: PlaybackStatus.loading,
            trackId: _currentTrackId,
            playbackRate: _playbackRate,
          );
          if (outgoingId != null) {
            unawaited(
              _serializeSuccessor(() async {
                final ids = client.readPlaylistEntryIds();
                final index = ids.indexOf(outgoingId);
                if (index >= 0 && client.playingEntryId != outgoingId) {
                  await _player.remove(index);
                }
                _retireNativeId(outgoingId);
                _confirmRemovedReader(outgoingId);
                await _releaseHttpSource(candidate.plan.fromOccurrence);
              }).catchError((Object _) => _nativeFailure('原生队列清理失败，请重新播放')),
            );
          }
          _transitions.add(
            PlaybackTransition(
              planToken: candidate.plan.planToken,
              fromOccurrence: candidate.plan.fromOccurrence,
              toOccurrence: candidate.plan.toOccurrence,
              incomingPosition: Duration.zero,
              outgoingFinalPosition: outgoingPosition,
            ),
          );
          _emit(incoming);
        }
      case NativePlaybackEventKind.property:
        if (id != _currentNativeId ||
            id != _loadedNativeId ||
            client.playingEntryId != id) {
          return;
        }
        switch (event.property) {
          case 'time-pos':
            final seconds = event.value;
            if (seconds is double && seconds.isFinite && seconds >= 0) {
              _emit(
                _lastState.copyWith(
                  position: Duration(microseconds: (seconds * 1000000).round()),
                ),
              );
            }
          case 'duration':
            final seconds = event.value;
            if (seconds is double && seconds.isFinite && seconds > 0) {
              _emit(
                _lastState.copyWith(
                  duration: Duration(microseconds: (seconds * 1000000).round()),
                ),
              );
            }
          case 'pause':
            if (event.value is bool) _nativePaused = event.value as bool;
            _publishNativeTransport();
          case 'paused-for-cache':
            if (event.value is bool) _nativeBuffering = event.value as bool;
            _publishNativeTransport();
          case 'eof-reached':
            if (event.value == true) _completeNative(id);
            if (event.value == false) {
              _nativeCompleted = false;
              _publishNativeTransport();
            }
        }
      case NativePlaybackEventKind.ended:
        if (event.reason == 0) {
          _completeNative(id);
        } else if (event.reason == 4 && id == _currentNativeId) {
          _nativeFailure('音频解码失败，请重试或切换歌曲');
        } else if (event.reason == 4 && _candidate?.nativeId == id) {
          _nativeFailure('下一首解码失败，请重试或切换歌曲');
        }
      case NativePlaybackEventKind.failure:
      case NativePlaybackEventKind.loadGate:
        break;
    }
  }

  void _publishNativeTransport() {
    if (_nativeCompleted || _nativePaused == null || _nativeBuffering == null) {
      return;
    }
    _emit(
      _lastState.copyWith(
        status: _nativePaused!
            ? PlaybackStatus.paused
            : (_nativeBuffering!
                  ? PlaybackStatus.loading
                  : PlaybackStatus.playing),
        clearErrorMessage: true,
      ),
    );
  }

  void _completeNative(int id) {
    if (id != _currentNativeId || _nativeCompleted) return;
    final candidate = _candidate;
    if (candidate != null && _isCandidateCurrent(candidate)) {
      if (identical(_appending, candidate)) _adoptAppendedCandidate(candidate);
      if (candidate.nativeId != null) return;
      _candidate = null;
    }
    _nativeCompleted = true;
    _emit(_lastState.copyWith(status: PlaybackStatus.completed));
  }

  @override
  bool get supportsPlaybackRate =>
      _player.platform is NativePlayer &&
      !_player.platform!.configuration.pitch;

  @override
  double get playbackRate => _playbackRate;

  @override
  Future<void> setPlaybackRate(double rate) {
    PlaybackRates.validate(rate);
    if (_disposed) return Future.error(StateError('播放引擎已关闭'));
    if (!supportsPlaybackRate) {
      return Future.error(UnsupportedError('当前播放引擎不支持保持音调的倍速播放'));
    }
    return _enqueuePlaybackRate(() => _setNativePlaybackRate(rate));
  }

  Future<void> _enqueuePlaybackRate(Future<void> Function() apply) {
    final operation = _playbackRateOperations.then((_) => apply());
    _playbackRateOperations = operation.catchError((Object _) {});
    return operation;
  }

  Future<void> _setNativePlaybackRate(double rate) async {
    if (_disposed) throw StateError('播放引擎已关闭');
    final native = _player.platform! as NativePlayer;
    // Keep media_kit's pitch-shift mode disabled: it replaces the af chain.
    // mpv's own pitch correction composes with the labelled equalizer filters.
    try {
      await native.setProperty('audio-pitch-correction', 'yes');
      if (await native.getProperty('audio-pitch-correction') != 'yes') {
        throw StateError('播放引擎未确认音调保持');
      }
      await _player.setRate(rate);
      final actual = double.tryParse(await native.getProperty('speed'));
      if (actual == null ||
          !actual.isFinite ||
          (actual - rate).abs() > 0.00001) {
        throw StateError('播放引擎未确认倍速');
      }
      _playbackRate = actual;
      _playbackRateConfirmed = true;
      _emit(_lastState.copyWith(playbackRate: actual));
    } catch (_) {
      // A command can apply before its acknowledgement fails. Reconcile the
      // actual native value without treating an unconfirmed setting as saved.
      var reconciled = false;
      try {
        final actual = double.tryParse(await native.getProperty('speed'));
        if (actual != null &&
            actual.isFinite &&
            actual >= PlaybackRates.minimum &&
            actual <= PlaybackRates.maximum) {
          _playbackRate = actual;
          reconciled =
              await native.getProperty('audio-pitch-correction') == 'yes';
          _emit(_lastState.copyWith(playbackRate: actual));
        }
      } catch (_) {}
      _playbackRateConfirmed = reconciled;
      if (!reconciled) {
        // With no trustworthy native rate, stop timeline extrapolation until a
        // retry confirms it. Do not keep playing behind an inaccurate OS rate.
        try {
          await _player.pause();
          _emit(
            _lastState.copyWith(
              status: PlaybackStatus.paused,
              errorMessage: '倍速状态未确认，请重试',
            ),
          );
        } catch (_) {}
      }
      rethrow;
    }
  }

  @override
  Future<void> load(
    PlaybackSource source, {
    Duration position = Duration.zero,
  }) => loadOccurrence(
    source,
    PlaybackOccurrence(trackId: source.trackId),
    position: position,
  );

  /// A composite deck must use its plan's identity, including repeated tracks.
  /// All identity mutation below precedes the first asynchronous suspension.
  @override
  Future<void> loadOccurrence(
    PlaybackSource source,
    PlaybackOccurrence occurrence, {
    Duration position = Duration.zero,
  }) async {
    if (occurrence.trackId != source.trackId) {
      throw ArgumentError('音源和播放身份的曲目不匹配');
    }
    if (_disposed) return;
    final generation = ++_operationGeneration;
    final sourceEpoch = httpSessionEpoch?.call();
    _playRequestGeneration++;
    final cancelling = cancelPreparedNext();
    final closingHttp = _releaseOtherHttpSources();
    for (final id in _nativeSlots.keys.toList()) {
      _retireNativeId(id);
    }
    _deferredNativeEvents.clear();
    _currentNativeId = null;
    _loadedNativeId = null;
    _nativeCompleted = false;
    _occurrence = occurrence;
    _currentSource = source;
    _httpSourceInvalidated = false;
    _nativeEventsActive = _canUseNativeEvents(source);
    _currentTrackId = source.trackId;
    _emit(
      PlaybackState(
        status: PlaybackStatus.loading,
        trackId: source.trackId,
        position: position,
        playbackRate: _playbackRate,
      ),
    );
    final incomingOccurrence = _occurrence!;
    var handedToNative = false;
    try {
      await Future.wait([cancelling, closingHttp]);
      if (_disposed || generation != _operationGeneration) return;
      if (_nativeEventsActive) await initializeNativeCapabilities();
      if (_disposed || generation != _operationGeneration) return;
      _nativeEventsActive =
          _nativeEventsActive && _nativeEvents != null && !_nativeEventsFailed;
      await _serializeSuccessor(() async {
        if (_disposed || generation != _operationGeneration) return;
        _openingPrimary = _nativeEventsActive;
        _openingSource = (
          occurrence: incomingOccurrence,
          source: source,
          generation: generation,
        );
        if (_openingPrimary) {
          _primaryBaseline = _nativeEvents!.readPlaylistEntryIds().toSet();
        }
        final occurrence = incomingOccurrence;
        final isFd = _isFdSource(source);
        if (isFd) _fdOpenInProgress++;
        try {
          if (isFd) _suppressPrefetchForFd();
          final media = await _mediaForSource(
            source,
            occurrence,
            generation: generation,
            epoch: sourceEpoch,
            position: position,
          );
          if (_disposed || generation != _operationGeneration) {
            await _releaseHttpSource(occurrence);
            return;
          }
          if (_nativeEventsActive) {
            await _player.setPlaylistMode(PlaylistMode.none);
          }
          handedToNative = true;
          if (isFd) _unconfirmedFdOccurrences.add(occurrence.token);
          await _player.open(media, play: false);
          await _releaseOtherHttpSources(occurrence);
          if (_disposed || generation != _operationGeneration) return;
          if (_nativeEventsActive) {
            _bindOpeningPrimary();
            if (_currentNativeId == null) {
              throw StateError('当前原生播放身份未确认');
            }
            _nativeEvents!.drain();
            _replayDeferredEvents();
          }
        } catch (_) {
          await _releaseHttpSource(occurrence);
          if (isFd && handedToNative && _openingPrimary) {
            // A native command may apply before its Future reports failure.
            // Bind whatever can be confirmed; otherwise keep prefetch off
            // until the owning player is destroyed.
            try {
              _bindOpeningPrimary();
            } catch (_) {}
          }
          rethrow;
        } finally {
          if (isFd) _fdOpenInProgress--;
          _restorePrefetchIfSafe();
          _openingPrimary = false;
          _openingSource = null;
        }
      });
      if (_disposed || generation != _operationGeneration) return;
      if (supportsPlaybackRate) {
        // Read the remembered value inside the serial operation, so a source
        // replacement cannot restore a stale rate over a newer user selection.
        await _enqueuePlaybackRate(() => _setNativePlaybackRate(_playbackRate));
      }
      if (_disposed || generation != _operationGeneration) return;
      await _applyVolume();
    } finally {
      if (!handedToNative &&
          _isFdSource(source) &&
          !_retiredOccurrences.isClosed) {
        // Admission can fail before mpv ever receives the FD (for example an
        // unavailable prefetch control). Do not retain such a lease forever.
        _retiredOccurrences.add(incomingOccurrence);
      }
    }
  }

  /// Attaches this player's own event client without opening an audio source.
  /// A successful Future alone does not imply queued/decoded audio readiness.
  @override
  Future<void> initializeNativeCapabilities() {
    if (_disposed) return Future.error(StateError('播放引擎已关闭'));
    return _nativeInitialization ??= _initializeNativeCapabilities();
  }

  Future<void> _initializeNativeCapabilities() async {
    if (_nativeEvents != null || _nativeEventsFailed) return;
    final native = _player.platform;
    if (native is! NativePlayer) return;
    try {
      final client = await MpvSuccessorEventClient.attach(native);
      if (_disposed) {
        await client.close();
        return;
      }
      _nativeEvents = client;
      _listenNativeEvents();
    } catch (_) {
      // Native client/ABI/option availability is an explicit capability, not
      // a reason to prevent ordinary single-source playback.
      _nativeEventsFailed = true;
    }
  }

  @override
  Future<void> play() async {
    if (_disposed) return;
    if (_httpSourceInvalidated) throw StateError(_httpSessionChangedMessage);
    final request = ++_playRequestGeneration;
    final source = _operationGeneration;
    bool isCurrent() =>
        !_disposed &&
        request == _playRequestGeneration &&
        source == _operationGeneration;

    Future<void> prepareAndPlay() async {
      // This action may have waited behind a native ReplayGain transaction.
      if (!isCurrent()) return;
      try {
        if (supportsPlaybackRate && !_playbackRateConfirmed) {
          await setPlaybackRate(_playbackRate);
        }
      } catch (_) {
        if (!isCurrent()) return;
        rethrow;
      }
      try {
        await _awaitConfirmedVolume();
      } catch (_) {
        if (!isCurrent()) return;
        rethrow;
      }
      if (isCurrent()) {
        if (_nativeEventsActive) {
          final wasCompleted = _nativeCompleted;
          try {
            _nativeEvents!.setPaused(false);
          } catch (_) {
            // An unpaced output can render the complete file between the
            // native command and pause readback (EOF may pause it again).
            // Only a newly confirmed terminal event satisfies that play;
            // unknown pause acknowledgements must still fail.
            _nativeEvents!.drain();
            if (wasCompleted ||
                !_nativeCompleted ||
                _nativeEventsFailed ||
                !isCurrent()) {
              rethrow;
            }
          }
        } else {
          await _player.play();
        }
      }
    }

    try {
      final replayGain = _nativeReplayGain;
      if (replayGain == null) {
        await prepareAndPlay();
      } else {
        await replayGain.runWhenConfirmed(prepareAndPlay);
      }
    } on ReplayGainStateUnknownException {
      if (!isCurrent()) return;
      const message = '响度状态未确认，请关闭响度补偿或重试';
      _emit(
        _lastState.copyWith(
          status: PlaybackStatus.paused,
          errorMessage: message,
        ),
      );
      throw StateError(message);
    }
  }

  @override
  Future<void> pause() async {
    if (_disposed) return;
    _playRequestGeneration++;
    if (_nativeEventsActive) {
      _nativeEvents!.setPaused(true);
    } else {
      await _player.pause();
    }
  }

  @override
  Future<void> seek(Duration position) async {
    if (_disposed) return;
    await cancelPreparedNext();
    final clamped = position < Duration.zero ? Duration.zero : position;
    await _player.seek(clamped);
    if (_currentTrackId != null) {
      _emit(_lastState.copyWith(position: clamped));
    }
  }

  @override
  Future<void> stop() async {
    if (_disposed) return;
    final generation = ++_operationGeneration;
    _playRequestGeneration++;
    final cancelling = cancelPreparedNext();
    final closingHttp = _releaseOtherHttpSources();
    _occurrence = null;
    _currentSource = null;
    _httpSourceInvalidated = false;
    _currentNativeId = null;
    _loadedNativeId = null;
    for (final id in _nativeSlots.keys.toList()) {
      _retireNativeId(id);
    }
    _deferredNativeEvents.clear();
    _currentTrackId = null;
    await Future.wait([cancelling, closingHttp]);
    await _serializeSuccessor(() => _player.stop());
    await _releaseOtherHttpSources();
    if (_disposed || generation != _operationGeneration) return;
    _emit(
      PlaybackState(status: PlaybackStatus.idle, playbackRate: _playbackRate),
    );
  }

  @override
  Future<void> setVolume(double volume) async {
    _volume = volume.clamp(0.0, 1.0);
    if (!_disposed) {
      await _applyVolume();
    }
  }

  @override
  Future<void> setMuted(bool muted) async {
    _muted = muted;
    if (!_disposed) {
      await _applyVolume();
    }
  }

  /// Private linear-amplitude envelope, independent of saved user volume.
  /// From first use onward every gain owner (mute/volume/EQ/ramp) verifies the
  /// native property; an unconfirmed write can never authorize a later play.
  @override
  Future<void> setTransitionGain(double linearAmplitude) async {
    if (!linearAmplitude.isFinite ||
        linearAmplitude < 0 ||
        linearAmplitude > 1) {
      throw ArgumentError.value(linearAmplitude, 'linearAmplitude');
    }
    if (_disposed) throw StateError('播放引擎已关闭');
    if (_player.platform is! NativePlayer) {
      throw UnsupportedError('当前播放引擎不支持可验证的过渡增益');
    }
    _transitionGain = linearAmplitude;
    _verifyTransitionGain = true;
    await _applyVolume();
    // A simultaneous user-volume/mute/EQ edit may extend the same owner queue.
    // Confirm its final combination before claiming this envelope is ready.
    await _awaitConfirmedVolume();
    if (_disposed ||
        _transitionGain != linearAmplitude ||
        !_transitionGainConfirmed) {
      throw StateError('过渡增益已被替换或尚未确认');
    }
  }

  Future<void> _applyVolume() {
    ++_volumeRevision;
    if (_verifyTransitionGain) _transitionGainConfirmed = false;
    // Read the desired state when this operation runs. A delayed old volume
    // write therefore cannot restore an obsolete ramp/mute/preamp snapshot.
    final operation = _volumeOperations.then((_) async {
      if (_disposed) return;
      final revision = _volumeRevision;
      final target = _muted
          ? 0.0
          // mpv percentage volume is cubic amplitude. The private envelope is
          // linear amplitude, so applying it directly would cube the fade.
          : _volume *
                100.0 *
                math.pow(10, _equalizerPreampDb / 60) *
                math.pow(_transitionGain, 1 / 3);
      try {
        await _player.setVolume(target);
        if (_verifyTransitionGain) {
          final native = _player.platform! as NativePlayer;
          final actual = double.tryParse(await native.getProperty('volume'));
          if (actual == null ||
              !actual.isFinite ||
              (target == 0 ? actual != 0 : (actual - target).abs() > 0.0001)) {
            throw StateError('播放引擎未确认过渡增益');
          }
        }
        if (revision == _volumeRevision) _transitionGainConfirmed = true;
      } catch (_) {
        if (_verifyTransitionGain) {
          _transitionGainConfirmed = false;
          _playRequestGeneration++;
          if (!_disposed) {
            try {
              await _player.pause();
            } catch (_) {}
            if (_currentTrackId != null) {
              _emit(
                _lastState.copyWith(
                  status: PlaybackStatus.paused,
                  errorMessage: '过渡增益状态未确认，请重试',
                ),
              );
            }
          }
        }
        rethrow;
      }
    });
    _volumeOperations = operation.catchError((Object _) {});
    return operation;
  }

  Future<void> _awaitConfirmedVolume() async {
    while (true) {
      final pending = _volumeOperations;
      await pending;
      if (identical(pending, _volumeOperations)) break;
    }
    if (_verifyTransitionGain && !_transitionGainConfirmed) {
      throw StateError('过渡增益状态未确认，请重试');
    }
  }

  @override
  Future<List<AudioOutputDeviceInfo>> listAudioDevices() async {
    if (_disposed) return const [];
    final native = _player.platform;
    if (native is NativePlayer) {
      // The plugin's observed snapshot can remain empty before the first
      // source opens. Query mpv's list subproperties so a saved output can be
      // restored before playback is allowed to reach the system default.
      final count = int.tryParse(
        await native.getProperty('audio-device-list/count'),
      );
      if (count == null || count < 0 || count > 256) {
        throw StateError('原生音频设备列表暂不可用');
      }
      final devices = <AudioOutputDeviceInfo>[];
      final names = <String>{};
      for (var index = 0; index < count; index++) {
        final name = await native.getProperty('audio-device-list/$index/name');
        final description = (await native.getProperty(
          'audio-device-list/$index/description',
        )).trim();
        if (name.trim().isEmpty || !names.add(name)) {
          throw StateError('原生音频设备列表已变化，请刷新后重试');
        }
        devices.add(
          AudioOutputDeviceInfo(
            id: name,
            label: name == 'auto'
                ? '系统默认输出设备'
                : description.isNotEmpty
                ? description
                : name,
          ),
        );
      }
      if (int.tryParse(await native.getProperty('audio-device-list/count')) !=
          count) {
        throw StateError('原生音频设备列表已变化，请刷新后重试');
      }
      if (_disposed) return const [];
      return devices;
    }
    final devices = _player.state.audioDevices;
    return [
      for (final device in devices)
        AudioOutputDeviceInfo(
          id: device.name,
          label: device.description.trim().isNotEmpty
              ? device.description.trim()
              : (device.name == 'auto' ? '系统默认输出设备' : device.name),
        ),
    ];
  }

  Future<void> _audioDeviceOperations = Future.value();

  @override
  Future<void> setAudioDevice(String deviceId) {
    if (_disposed) return Future.error(StateError('播放引擎已关闭'));
    final operation = _audioDeviceOperations.then((_) async {
      if (_disposed) throw StateError('播放引擎已关闭');
      await _setAudioDevice(deviceId);
    });
    _audioDeviceOperations = operation.catchError((Object _) {});
    return operation;
  }

  Future<void> _setAudioDevice(String deviceId) async {
    final targetId = deviceId.trim().isEmpty ? 'auto' : deviceId.trim();
    final devices = await listAudioDevices();
    if (_disposed) throw StateError('播放引擎已关闭');
    final matched = devices
        .where((device) => device.id == targetId)
        .firstOrNull;
    if (matched == null) {
      throw ArgumentError.value(deviceId, 'deviceId', 'Unknown audio device');
    }
    final previous = await readAudioDeviceId();
    try {
      await _player.setAudioDevice(AudioDevice(matched.id, matched.label));
      if (await readAudioDeviceId() != targetId) {
        throw StateError('音频输出设备未确认');
      }
    } catch (error, stack) {
      // media_kit can log an mpv failure and still complete its Future. Never
      // keep playing through an output whose identity could not be confirmed.
      try {
        await pause();
      } catch (_) {}
      if (!_disposed && devices.any((device) => device.id == previous)) {
        try {
          await _player.setAudioDevice(AudioDevice(previous, ''));
          if (await readAudioDeviceId() != previous) {
            throw StateError('原输出设备未能恢复');
          }
        } catch (_) {
          // Keep paused; the caller retains the failure and a retry path.
        }
      }
      Error.throwWithStackTrace(error, stack);
    }
  }

  @override
  Future<String> readAudioDeviceId() async {
    if (_disposed) throw StateError('播放引擎已关闭');
    final native = _player.platform;
    if (native is! NativePlayer) {
      throw UnsupportedError('当前播放引擎无法确认输出设备');
    }
    final id = (await native.getProperty('audio-device')).trim();
    if (id.isEmpty) throw StateError('播放引擎未确认输出设备');
    return id;
  }

  void _emit(PlaybackState state) {
    if (_httpSourceInvalidated &&
        (state.status != PlaybackStatus.error ||
            state.errorMessage != _httpSessionChangedMessage)) {
      // Queued native observations or END_FILE after logout must not revive
      // the old source, clear its account error, or auto-advance the queue.
      return;
    }
    // Capture identity now: native transitions are synchronous, while the
    // state stream is asynchronous. A queued A state may arrive after an A→A
    // repeat committed and still needs to identify the outgoing occurrence.
    final occurrence = _occurrence;
    final snapshot = state.copyWith(
      occurrenceToken: occurrence?.token,
      clearOccurrenceToken: occurrence == null,
    );
    _lastState = snapshot;
    if (!_controller.isClosed) {
      _controller.add(snapshot);
    }
  }

  @override
  Future<void> dispose() => _disposal ??= _dispose();

  Future<void> _dispose() async {
    _disposed = true;
    _operationGeneration++;
    _playRequestGeneration++;
    _candidate = null;
    final closingHttp = httpSourceBridge?.close();
    for (final sub in _subscriptions) {
      await sub.cancel();
    }
    await _playbackRateOperations;
    await _volumeOperations;
    await _audioDeviceOperations;
    await _successorOperations;
    await _nativeInitialization;
    await _nativeEventSubscription?.cancel();
    await _nativeEvents?.close();
    await _nativeReplayGain?.close();
    await _nativeEqualizer?.close();
    try {
      await _player.dispose();
    } finally {
      // Transport revocation is independent of native reader retirement and
      // must also happen if native destruction reports an error.
      await _releaseOtherHttpSources();
      await closingHttp;
    }
    // Only the owning player's disposal proves retirement if event delivery
    // failed or an unplayed prefetched item never produced END_FILE.
    for (final id in _nativeReaders.keys.toList()) {
      _confirmReaderRetired(id);
    }
    await _controller.close();
    await _transitions.close();
    await _retiredOccurrences.close();
  }
}

final class _NativeReader {
  const _NativeReader(
    this.occurrence, {
    required this.isFd,
    required this.withoutPrefetch,
  });
  final PlaybackOccurrence occurrence;
  final bool isFd;
  final bool withoutPrefetch;
}

final class _NativeSuccessor {
  _NativeSuccessor(this.plan, this.generation);
  final SuccessorPlan plan;
  final int generation;
  Set<int> baseline = {};
  int? nativeId;
  bool committed = false;
  bool handedToNative = false;
}

/// Lightweight no-op playback engine used as a safe fallback in tests.
class NoopPlaybackEngine implements PlaybackEngine {
  final _controller = StreamController<PlaybackState>.broadcast();
  PlaybackState _state = const PlaybackState(status: PlaybackStatus.idle);

  @override
  Stream<PlaybackState> get states => _controller.stream;

  @override
  Future<void> load(
    PlaybackSource source, {
    Duration position = Duration.zero,
  }) async {
    _state = PlaybackState(
      status: PlaybackStatus.paused,
      trackId: source.trackId,
      position: position,
    );
    _controller.add(_state);
  }

  @override
  Future<void> play() async {
    _state = _state.copyWith(status: PlaybackStatus.playing);
    _controller.add(_state);
  }

  @override
  Future<void> pause() async {
    _state = _state.copyWith(status: PlaybackStatus.paused);
    _controller.add(_state);
  }

  @override
  Future<void> seek(Duration position) async {
    _state = _state.copyWith(position: position);
    _controller.add(_state);
  }

  @override
  Future<void> stop() async {
    _state = const PlaybackState(status: PlaybackStatus.idle);
    _controller.add(_state);
  }

  @override
  Future<void> setVolume(double volume) async {}

  @override
  Future<void> setMuted(bool muted) async {}

  @override
  Future<List<AudioOutputDeviceInfo>> listAudioDevices() async => const [
    AudioOutputDeviceInfo(id: 'auto', label: '系统默认输出设备'),
  ];

  @override
  Future<void> setAudioDevice(String deviceId) async {}

  @override
  Future<void> dispose() => _controller.close();
}
