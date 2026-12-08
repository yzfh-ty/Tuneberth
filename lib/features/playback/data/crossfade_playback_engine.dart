import 'dart:async';
import 'dart:math' as math;

import '../domain/crossfade_control.dart';
import '../domain/playback_engine.dart';
import '../domain/playback_source.dart';
import '../domain/playback_transition.dart';

/// Two real playback owners with one public timeline. The host must explicitly
/// supply an output capability and a settings transaction barrier. This class
/// does not infer audible overlap from a Player's playing property and is not
/// enabled in the application until common-output platform validation passes.
///
/// HTTP and descriptor overlap require explicit host and per-deck support.
/// The normal single-deck successor path remains available when overlap is off.
final class CrossfadePlaybackEngine
    implements
        PlaybackEngine,
        PlaybackRateControl,
        SuccessorPlaybackControl,
        NativeSourceLifetimeControl,
        CrossfadeControl {
  CrossfadePlaybackEngine({
    required CrossfadeDeck primary,
    required this.createStandby,
    required this.configureDeck,
    required Future<void> Function(Future<void> Function())
    runWhenSettingsConfirmed,
    this.onDeckDisposed,
    CrossfadeSettings settings = const CrossfadeSettings(),
    this.outputCapability = CrossfadeCapability.unsupported,
    Duration Function()? elapsed,
    bool automaticTick = true,
    this.startTimeout = const Duration(seconds: 2),
    this.tickInterval = const Duration(milliseconds: 25),
  }) : _settingsGate = runWhenSettingsConfirmed,
       _settings = settings {
    settings.validate();
    if (startTimeout <= Duration.zero || tickInterval <= Duration.zero) {
      throw ArgumentError('Crossfade timeouts must be positive');
    }
    final stopwatch = Stopwatch()..start();
    _elapsed = elapsed ?? () => stopwatch.elapsed;
    _current = _attach(primary);
    if (automaticTick) {
      _timer = Timer.periodic(tickInterval, (_) {
        unawaited(pump().catchError((Object _) {}));
      });
    }
  }

  final CrossfadeDeck Function() createStandby;
  final Future<void> Function(CrossfadeDeck) configureDeck;
  final Future<void> Function(Future<void> Function()) _settingsGate;
  final Future<void> Function(CrossfadeDeck)? onDeckDisposed;
  final CrossfadeCapability outputCapability;
  final Duration startTimeout;
  final Duration tickInterval;
  late final Duration Function() _elapsed;
  final _states = StreamController<PlaybackState>.broadcast();
  final _transitions = StreamController<PlaybackTransition>.broadcast(
    sync: true,
  );
  final _retired = StreamController<PlaybackOccurrence>.broadcast(sync: true);
  final _outgoing = StreamController<OutgoingPlaybackEnded>.broadcast(
    sync: true,
  );
  final _slots = <_DeckSlot>{};
  final _retiredTokens = Set<Object>.identity();
  final _nativePlans = Map<Object, SuccessorPlan>.identity();
  late _DeckSlot _current;
  _DeckSlot? _secondary;
  _CrossfadeCandidate? _candidate;
  _OutgoingTail? _tail;
  PlaybackOccurrence? _occurrence;
  Object? _confirmedSourceToken;
  PlaybackState _lastState = const PlaybackState(status: PlaybackStatus.idle);
  CrossfadeSettings _settings;
  Future<void> _operations = Future.value();
  Future<void>? _disposal;
  Future<void>? _pulse;
  Timer? _timer;
  int _generation = 0;
  int _settingsChanges = 0;
  int _playIntent = 0;
  bool _wantsPlaying = false;
  bool _disposed = false;
  double _volume = 0.7;
  bool _muted = false;
  double _rate = 1;
  bool _rateConfirmed = true;
  bool _outputConfirmed = true;
  String? _deviceId;

  @override
  Stream<PlaybackState> get states => _states.stream.where((state) {
    final token = state.occurrenceToken;
    return token == null || identical(token, _occurrence?.token);
  });
  @override
  Stream<PlaybackTransition> get transitions => _transitions.stream;
  @override
  Stream<PlaybackOccurrence> get retiredOccurrences => _retired.stream;
  @override
  Stream<OutgoingPlaybackEnded> get outgoingPlaybackEnded => _outgoing.stream;
  @override
  PlaybackOccurrence? get currentOccurrence => _occurrence;
  @override
  CrossfadeSettings get crossfadeSettings => _settings;
  @override
  Duration get successorPreparationLeadTime => _settings.enabled
      ? _settings.duration + const Duration(seconds: 5)
      : const Duration(seconds: 5);

  bool _supportsOverlapSource(PlaybackSource? source, CrossfadeDeck deck) {
    if (source == null || !outputCapability.supportsSource(source)) {
      return false;
    }
    if (source.uri.isScheme('http') || source.uri.isScheme('https')) {
      return deck.successorCapability.supportsHttpSources;
    }
    if (source.uri.isScheme('fd')) {
      return deck.successorCapability.supportsFileDescriptors;
    }
    return source.uri.isScheme('file');
  }

  bool get _sourceConfirmed =>
      _occurrence != null &&
      identical(_confirmedSourceToken, _occurrence!.token) &&
      identical(_current.occurrence?.token, _occurrence!.token);

  void _requireConfirmedSource() {
    if (!_sourceConfirmed) throw StateError('当前音源尚未确认装载，请重新加载');
  }

  @override
  CrossfadeCapability get crossfadeCapability => CrossfadeCapability(
    available:
        !_disposed &&
        _sourceConfirmed &&
        _outputConfirmed &&
        outputCapability.available &&
        _supportsOverlapSource(_current.source, _current.deck),
    outputVerified: outputCapability.outputVerified,
    supportsHttpSources:
        outputCapability.supportsHttpSources &&
        _current.deck.successorCapability.supportsHttpSources,
    supportsFileDescriptors:
        outputCapability.supportsFileDescriptors &&
        _current.deck.successorCapability.supportsFileDescriptors,
    unavailableReason: !outputCapability.available
        ? outputCapability.unavailableReason ?? '当前输出尚未开放双播放器重叠'
        : !_sourceConfirmed
        ? '当前音源尚未确认装载'
        : !_supportsOverlapSource(_current.source, _current.deck)
        ? '当前来源未提供已确认的独立传输或描述符生命周期'
        : null,
  );

  @override
  SuccessorCapability get successorCapability {
    if (_disposed ||
        !_sourceConfirmed ||
        !_rateConfirmed ||
        !_outputConfirmed ||
        _settingsChanges != 0 ||
        _tail != null ||
        _secondary != null ||
        _candidate != null) {
      return SuccessorCapability.unsupported;
    }
    if (!_settings.enabled || !crossfadeCapability.available) {
      return _current.deck.successorCapability;
    }
    return SuccessorCapability(
      nativeAvailable: _occurrence != null && _rateConfirmed,
      supportsHttpSources: crossfadeCapability.supportsHttpSources,
      supportsFileDescriptors: crossfadeCapability.supportsFileDescriptors,
      unavailableReason: '交叉淡化需独立播放资源，重叠尾部退休后才能准备下一项',
    );
  }

  @override
  bool get supportsPlaybackRate =>
      !_disposed && _slots.every((slot) => slot.deck.supportsPlaybackRate);
  @override
  double get playbackRate => _rate;

  _DeckSlot _attach(CrossfadeDeck deck) {
    final slot = _DeckSlot(deck);
    _slots.add(slot);
    slot.subscriptions.add(
      deck.states.listen((state) => _onState(slot, state)),
    );
    slot.subscriptions.add(
      deck.transitions.listen((event) {
        if (_disposed || !identical(slot, _current)) return;
        if (!identical(event.fromOccurrence.token, _occurrence?.token)) return;
        _occurrence = event.toOccurrence;
        _confirmedSourceToken = event.toOccurrence.token;
        slot.occurrence = event.toOccurrence;
        slot.source = _nativePlans.remove(event.planToken)?.source;
        _nativePlans.clear();
        slot.readers[event.toOccurrence.token] = event.toOccurrence;
        _transitions.add(event);
      }),
    );
    slot.subscriptions.add(
      deck.retiredOccurrences.listen((event) {
        slot.readers.remove(event.token);
        _publishRetirement(event);
      }),
    );
    return slot;
  }

  void _publishRetirement(PlaybackOccurrence occurrence) {
    if (_retiredTokens.add(occurrence.token) && !_retired.isClosed) {
      _retired.add(occurrence);
    }
    // Bounded duplicate suppression. A live slot retains its own ownership map.
    if (_retiredTokens.length > 256) {
      _retiredTokens.remove(_retiredTokens.first);
    }
  }

  void _onState(_DeckSlot slot, PlaybackState state) {
    if (_disposed || slot.closed) return;
    final token = state.occurrenceToken;
    if (token != null && !identical(token, slot.occurrence?.token)) return;
    slot.state = state;
    final candidate = _candidate;
    if (candidate != null && identical(candidate.slot, slot)) {
      if (state.status == PlaybackStatus.playing &&
          identical(token, candidate.plan.toOccurrence.token)) {
        if (!candidate.playing.isCompleted) candidate.playing.complete();
      }
      if (state.status == PlaybackStatus.error ||
          state.status == PlaybackStatus.completed) {
        candidate.failed = true;
        if (!candidate.playing.isCompleted) candidate.playing.complete();
      }
      return;
    }
    final tail = _tail;
    if (tail != null && identical(tail.slot, slot)) {
      if (state.status == PlaybackStatus.completed ||
          state.status == PlaybackStatus.error) {
        tail.completed = state.status == PlaybackStatus.completed;
        _automatically(() => _enqueue(() => _finishTail()));
      }
      return;
    }
    if (!identical(slot, _current) || !identical(token, _occurrence?.token)) {
      return;
    }
    if (state.status == PlaybackStatus.completed ||
        state.status == PlaybackStatus.error) {
      if (state.status == PlaybackStatus.error) _confirmedSourceToken = null;
      _wantsPlaying = false;
      _playIntent++;
      _tail?.freeze(_elapsed());
      final stale = _takeCandidate();
      _automatically(
        () => _enqueue(() async {
          await _discardCandidate(stale);
          await _finishTail();
          if (state.status == PlaybackStatus.error) await _pauseOwners();
        }),
      );
    }
    _publish(state.copyWith(playbackRate: _rate));
  }

  void _publish(PlaybackState state) {
    _lastState = state;
    if (!_states.isClosed) _states.add(state);
  }

  Future<T> _enqueue<T>(Future<T> Function() action) {
    if (_disposed) return Future.error(StateError('播放引擎已关闭'));
    final next = _operations.then((_) => action());
    _operations = next.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return next;
  }

  void _automatically(Future<void> Function() action) {
    if (_disposed) return;
    unawaited(
      action().catchError((Object error, StackTrace _) {
        if (!_disposed) {
          _wantsPlaying = false;
          _publish(
            _lastState.copyWith(
              status: PlaybackStatus.error,
              errorMessage: error.toString(),
            ),
          );
        }
      }),
    );
  }

  Future<void> _ensureConfigured(_DeckSlot slot) async {
    if (slot.configured) return;
    await slot.deck.setTransitionGain(0);
    if (!slot.deck.transitionGainConfirmed) {
      throw StateError('备用播放器静音未确认');
    }
    slot.gain = 0;
    await slot.deck.pause();
    await configureDeck(slot.deck);
    await slot.deck.setVolume(_volume);
    await slot.deck.setMuted(_muted);
    if (slot.deck.supportsPlaybackRate) {
      await slot.deck.setPlaybackRate(_rate);
    } else if (_rate != 1) {
      throw UnsupportedError('备用播放器不支持当前倍速');
    }
    await slot.deck.initializeNativeCapabilities();
    final device = _deviceId;
    if (device != null) await _applyDevice(slot, device);
    slot.configured = true;
  }

  Future<void> _gain(_DeckSlot slot, double value) async {
    await slot.deck.setTransitionGain(value);
    if (!slot.deck.transitionGainConfirmed) throw StateError('过渡音量未确认');
    slot.gain = value;
  }

  @override
  Future<void> load(
    PlaybackSource source, {
    Duration position = Duration.zero,
  }) {
    if (_disposed) return Future.error(StateError('播放引擎已关闭'));
    final occurrence = PlaybackOccurrence(trackId: source.trackId);
    _nativePlans.clear();
    // SAF and other borrowed-source owners observe this identity immediately.
    _occurrence = occurrence;
    // Public identity admission is not proof that native source replacement
    // succeeded. Invalidate before any await so queued play/seek cannot resume
    // the previous raw source after a pause, setup or load failure.
    _confirmedSourceToken = null;
    final generation = ++_generation;
    _wantsPlaying = false;
    _playIntent++;
    final stale = _takeCandidate();
    var handedToDeck = false;
    final pausing = _pauseOwners();
    unawaited(pausing.catchError((Object _) {}));
    return _enqueue(() async {
      try {
        await pausing;
        await _discardCandidate(stale);
        await _finishTail();
        if (generation != _generation) return;
        final slot = _current;
        await _ensureConfigured(slot);
        await _gain(slot, 0);
        await slot.deck.pause();
        if (generation != _generation) return;
        slot.source = source;
        slot.occurrence = occurrence;
        slot.readers[occurrence.token] = occurrence;
        handedToDeck = true;
        await slot.deck.loadOccurrence(source, occurrence, position: position);
        if (generation != _generation) return;
        final state = slot.deck.lastPlaybackState;
        if (!identical(state.occurrenceToken, occurrence.token) ||
            !identical(slot.deck.currentOccurrence?.token, occurrence.token) ||
            state.status == PlaybackStatus.playing ||
            state.status == PlaybackStatus.error ||
            state.status == PlaybackStatus.completed) {
          throw StateError('当前播放器未确认暂停装载');
        }
        _confirmedSourceToken = occurrence.token;
        await _gain(slot, 1);
        if (generation != _generation) return;
        _publish(slot.deck.lastPlaybackState.copyWith(playbackRate: _rate));
      } catch (error, stack) {
        if (identical(_occurrence?.token, occurrence.token)) {
          _confirmedSourceToken = null;
        }
        for (final slot in _slots.where((slot) => !slot.closed).toList()) {
          try {
            await _gain(slot, 0);
          } catch (_) {}
        }
        await _pauseOwnersBestEffort();
        if (identical(_occurrence?.token, occurrence.token)) {
          _publish(
            PlaybackState(
              status: PlaybackStatus.error,
              trackId: source.trackId,
              occurrenceToken: occurrence.token,
              position: position,
              playbackRate: _rate,
              errorMessage: error.toString(),
            ),
          );
        }
        Error.throwWithStackTrace(error, stack);
      } finally {
        // Configuration, cancellation or supersession may finish before the
        // descriptor ever reaches a deck. Its published logical identity is
        // not a native reader; release that new loan without touching old ones.
        if (!handedToDeck && source.uri.isScheme('fd')) {
          _publishRetirement(occurrence);
        }
      }
    });
  }

  Future<PreparedSuccessor> _rejectPreparation(
    SuccessorPlan plan,
    Object error,
  ) {
    _retireUnhandedDescriptor(plan);
    return Future.error(error);
  }

  void _retireUnhandedDescriptor(SuccessorPlan plan) {
    if (!plan.source.uri.isScheme('fd')) return;
    final token = plan.toOccurrence.token;
    // Invalid plans cannot retire an active, prepared or previously borrowed
    // occurrence merely by reusing its identity.
    if (identical(token, _occurrence?.token) ||
        identical(token, _candidate?.plan.toOccurrence.token) ||
        _slots.any((slot) => slot.readers.containsKey(token)) ||
        _nativePlans.values.any(
          (value) => identical(value.toOccurrence.token, token),
        )) {
      return;
    }
    _publishRetirement(plan.toOccurrence);
  }

  @override
  Future<PreparedSuccessor> prepareNext(SuccessorPlan plan) {
    if (_disposed) return _rejectPreparation(plan, StateError('播放引擎已关闭'));
    if (_settingsChanges != 0) {
      return _rejectPreparation(plan, StateError('交叉淡化设置正在更新'));
    }
    if (!_sourceConfirmed) {
      return _rejectPreparation(plan, StateError('当前音源尚未确认装载'));
    }
    if (plan.strategy != SuccessorTransitionStrategy.crossfade) {
      if (_candidate != null ||
          _tail != null ||
          _secondary != null ||
          !_rateConfirmed ||
          !_outputConfirmed) {
        return _rejectPreparation(plan, StateError('上一段重叠资源尚未退休'));
      }
      final slot = _current;
      _nativePlans.clear();
      _nativePlans[plan.planToken] = plan;
      return slot.deck
          .prepareNext(plan)
          .then(
            (prepared) {
              if (!_retiredTokens.contains(plan.toOccurrence.token)) {
                slot.readers[plan.toOccurrence.token] = plan.toOccurrence;
              }
              return prepared;
            },
            onError: (Object error, StackTrace stack) {
              _nativePlans.remove(plan.planToken);
              Error.throwWithStackTrace(error, stack);
            },
          );
    }
    if (!_settings.enabled ||
        !crossfadeCapability.available ||
        !successorCapability.supportsSource(plan.source) ||
        !crossfadeCapability.supportsSource(plan.source) ||
        !_wantsPlaying ||
        !identical(plan.fromOccurrence.token, _occurrence?.token) ||
        identical(plan.fromOccurrence.token, plan.toOccurrence.token) ||
        plan.toOccurrence.trackId != plan.source.trackId) {
      return _rejectPreparation(plan, StateError('当前来源、输出或播放身份不允许交叉淡化'));
    }
    final duration = plan.crossfadeDuration == Duration.zero
        ? _settings.duration
        : plan.crossfadeDuration;
    if (duration <= Duration.zero || duration > const Duration(seconds: 12)) {
      return _rejectPreparation(
        plan,
        ArgumentError.value(duration, 'crossfadeDuration'),
      );
    }
    final candidate = _CrossfadeCandidate(plan, _generation, duration);
    _candidate = candidate;
    return _enqueue(() async {
      try {
        if (!_candidateCurrent(candidate)) throw StateError('下一首计划已失效');
        final slot = _attach(createStandby());
        _secondary = slot;
        candidate.slot = slot;
        await _ensureConfigured(slot);
        if (!_candidateCurrent(candidate)) throw StateError('下一首计划已失效');
        if (!_supportsOverlapSource(plan.source, slot.deck)) {
          throw StateError('备用播放器未确认该来源的独立播放资源');
        }
        slot.source = plan.source;
        slot.occurrence = plan.toOccurrence;
        slot.readers[plan.toOccurrence.token] = plan.toOccurrence;
        candidate.handedToDeck = true;
        await slot.deck.loadOccurrence(plan.source, plan.toOccurrence);
        if (!_candidateCurrent(candidate)) throw StateError('下一首计划已失效');
        final state = slot.deck.lastPlaybackState;
        if (!identical(state.occurrenceToken, plan.toOccurrence.token) ||
            state.status == PlaybackStatus.playing ||
            state.status == PlaybackStatus.error ||
            state.status == PlaybackStatus.completed ||
            !slot.deck.transitionGainConfirmed) {
          throw StateError('备用播放器未确认暂停装载');
        }
        slot.state = state;
        candidate.armed = true;
        // Opening paused is not proof of decoded samples or audible readiness.
        return PreparedSuccessor(
          planToken: plan.planToken,
          level: SuccessorPreparationLevel.nativeQueued,
        );
      } catch (_) {
        if (identical(_candidate, candidate)) _candidate = null;
        await _discardCandidate(candidate);
        rethrow;
      }
    });
  }

  bool _candidateCurrent(_CrossfadeCandidate candidate) =>
      !_disposed &&
      identical(_candidate, candidate) &&
      candidate.generation == _generation &&
      identical(candidate.plan.fromOccurrence.token, _occurrence?.token) &&
      !candidate.failed;

  _CrossfadeCandidate? _takeCandidate([Object? token]) {
    final candidate = _candidate;
    if (candidate != null &&
        (token == null || identical(candidate.plan.planToken, token))) {
      _candidate = null;
      return candidate;
    }
    return null;
  }

  @override
  Future<void> cancelPreparedNext([Object? planToken]) {
    if (planToken == null) {
      _nativePlans.clear();
    } else {
      _nativePlans.remove(planToken);
    }
    final stale = _takeCandidate(planToken);
    if (_disposed) return Future.value();
    if (stale == null) return _current.deck.cancelPreparedNext(planToken);
    return _enqueue(() => _discardCandidate(stale));
  }

  Future<void> _discardCandidate(_CrossfadeCandidate? candidate) async {
    final slot = candidate?.slot;
    if (slot == null || identical(slot, _current) || slot.closed) {
      if (candidate != null && !candidate.handedToDeck) {
        _retireUnhandedDescriptor(candidate.plan);
      }
      return;
    }
    // Successful player destruction is the final proof for readers that never
    // generated END_FILE. Stop/remove acknowledgements are not used as proof.
    try {
      await _closeSlot(slot);
    } catch (_) {
      _wantsPlaying = false;
      await _pauseOwnersBestEffort();
      rethrow;
    } finally {
      if (candidate != null && !candidate.handedToDeck) {
        _retireUnhandedDescriptor(candidate.plan);
      }
    }
    if (identical(_secondary, slot)) _secondary = null;
  }

  /// Coalesces periodic work: at most one gain/start operation may be pending.
  /// Exposed for deterministic state-machine tests, not as a rendering clock.
  Future<void> pump() {
    if (_disposed) return Future.value();
    final pending = _pulse;
    if (pending != null) return pending;
    final pulse = _enqueue(() async {
      try {
        await _pump();
      } catch (error, stack) {
        await _pauseOwnersBestEffort();
        _wantsPlaying = false;
        _tail?.freeze(_elapsed());
        _publish(
          _lastState.copyWith(
            status: PlaybackStatus.error,
            errorMessage: error.toString(),
          ),
        );
        Error.throwWithStackTrace(error, stack);
      }
    });
    _pulse = pulse;
    unawaited(
      pulse.then<void>(
        (_) {
          if (identical(_pulse, pulse)) _pulse = null;
        },
        onError: (Object _, StackTrace _) {
          if (identical(_pulse, pulse)) _pulse = null;
        },
      ),
    );
    return pulse;
  }

  Future<void> _pump() async {
    if (!_wantsPlaying || _disposed) return;
    final tail = _tail;
    if (tail != null) {
      if (_current.state.status != PlaybackStatus.playing ||
          tail.slot.state.status != PlaybackStatus.playing) {
        tail.freeze(_elapsed());
        return;
      }
      tail.resume(_elapsed());
      final elapsed = tail.elapsed(_elapsed());
      final progress = (elapsed.inMicroseconds / tail.duration.inMicroseconds)
          .clamp(0.0, 1.0);
      // Cuts precede boosts. Slow command delivery must not leave both real
      // outputs near full gain during a delayed jump in envelope progress.
      await _gain(tail.slot, 1 - progress);
      if (!identical(_tail, tail) || !_wantsPlaying || _disposed) return;
      await _gain(_current, progress);
      if (progress >= 1) await _finishTail();
      return;
    }
    final candidate = _candidate;
    if (candidate == null ||
        !candidate.armed ||
        !_candidateCurrent(candidate)) {
      return;
    }
    final state = _current.state;
    final duration = state.duration;
    if (state.status != PlaybackStatus.playing ||
        duration == null ||
        duration <= state.position ||
        !_rateConfirmed) {
      return;
    }
    final remainingMicros = (duration - state.position).inMicroseconds / _rate;
    if (remainingMicros > candidate.duration.inMicroseconds) return;
    await _startCandidate(candidate);
  }

  Future<void> _startCandidate(_CrossfadeCandidate candidate) async {
    final incoming = candidate.slot!;
    final outgoing = _current;
    final intent = _playIntent;
    bool allowed() =>
        _candidateCurrent(candidate) && _wantsPlaying && intent == _playIntent;
    candidate.starting = true;
    try {
      await _settingsGate(() async {
        if (!allowed()) throw StateError('交叉淡化起播意图已失效');
        final initial = math.min(
          0.01,
          tickInterval.inMicroseconds / candidate.duration.inMicroseconds,
        );
        final initialMicros = (initial * candidate.duration.inMicroseconds)
            .round();
        // Set the tiny entrance gain while B is still paused. Waiting for a
        // slow gain setter after starting B would silently skip its beginning.
        // Gain confirmation, play and playing confirmation share one deadline.
        await (() async {
          await _gain(incoming, initial);
          if (!allowed()) throw StateError('交叉淡化起播意图已失效');
          await incoming.deck.play();
          await candidate.playing.future;
        })().timeout(startTimeout);
        if (!allowed()) {
          await _gain(incoming, 0);
          throw StateError('交叉淡化起播意图已失效');
        }
        if (incoming.state.status != PlaybackStatus.playing) {
          throw StateError('备用播放器起播未确认');
        }
        // Only now does B own the public identity. A's later EOF/error/position
        // is private tail state and can never advance the public queue.
        _candidate = null;
        _current = incoming;
        _secondary = outgoing;
        _occurrence = candidate.plan.toOccurrence;
        _confirmedSourceToken = candidate.plan.toOccurrence.token;
        _tail = _OutgoingTail(
          slot: outgoing,
          occurrence: candidate.plan.fromOccurrence,
          duration: candidate.duration,
          accumulated: Duration(microseconds: initialMicros),
          resumedAt: _elapsed(),
        );
        _transitions.add(
          PlaybackTransition(
            planToken: candidate.plan.planToken,
            fromOccurrence: candidate.plan.fromOccurrence,
            toOccurrence: candidate.plan.toOccurrence,
            incomingPosition: incoming.state.position,
            outgoingFinalPosition: outgoing.state.position,
            reason: PlaybackTransitionReason.crossfadeIdentityCommit,
          ),
        );
        _publish(incoming.state.copyWith(playbackRate: _rate));
        await _gain(outgoing, 1 - initial);
      });
    } catch (error, stack) {
      candidate.failed = true;
      if (identical(_current, incoming)) {
        // Never put A's audio behind B's title after a committed B failure.
        await _pauseOwnersBestEffort();
        await _finishTail();
        Error.throwWithStackTrace(error, stack);
      }
      if (identical(_candidate, candidate)) _candidate = null;
      await _discardCandidate(candidate);
      await _gain(outgoing, 1);
      // Preparation/start failure is optional. The still-current A continues,
      // and normal EOF advancement can select B without consuming this plan.
    }
  }

  Future<void> _finishTail() async {
    final tail = _tail;
    if (tail == null) {
      // Retained cleanup failures are quarantined until owning destruction is
      // actually confirmed. Never create a third slot or resume around them.
      final retained = _secondary;
      if (retained != null && _candidate == null) {
        await _closeSlot(retained);
        if (identical(_secondary, retained)) _secondary = null;
        if (_sourceConfirmed) await _gain(_current, 1);
      }
      return;
    }
    tail.freeze(_elapsed());
    final slot = tail.slot;
    Object? firstError;
    StackTrace? firstStack;
    try {
      await _gain(slot, 0);
    } catch (error, stack) {
      firstError = error;
      firstStack = stack;
    }
    // A rejected mute must not prevent the independent pause/destruction
    // attempts. History remains pending until actual owning destruction.
    try {
      await slot.deck.pause();
    } catch (error, stack) {
      firstError ??= error;
      firstStack ??= stack;
    }
    try {
      await _closeSlot(slot);
      if (identical(_secondary, slot)) _secondary = null;
      if (identical(_tail, tail)) _tail = null;
      final finalState = slot.deck.lastPlaybackState;
      if (!_outgoing.isClosed) {
        _outgoing.add(
          OutgoingPlaybackEnded(
            occurrence: tail.occurrence,
            finalPosition: finalState.position,
            completed:
                tail.completed || finalState.status == PlaybackStatus.completed,
          ),
        );
      }
    } catch (error, stack) {
      tail.retirementFailed = true;
      firstError ??= error;
      firstStack ??= stack;
    }
    if (firstError != null) {
      _wantsPlaying = false;
      _playIntent++;
      await _pauseOwnersBestEffort();
    }
    if (_tail == null && _sourceConfirmed) {
      try {
        await _gain(_current, 1);
      } catch (error, stack) {
        firstError ??= error;
        firstStack ??= stack;
      }
    }
    if (firstError != null) {
      _wantsPlaying = false;
      _playIntent++;
      await _pauseOwnersBestEffort();
      Error.throwWithStackTrace(firstError, firstStack!);
    }
  }

  @override
  Future<void> finishOutgoingPlayback() => _enqueue(() => _finishTail());

  @override
  Future<void> play() {
    final intent = ++_playIntent;
    _wantsPlaying = true;
    return _enqueue(() async {
      try {
        await _settingsGate(() async {
          _requireConfirmedSource();
          if (!_rateConfirmed) throw StateError('倍速状态未确认');
          if (!_outputConfirmed ||
              (_tail?.retirementFailed ?? false) ||
              (_secondary != null && _tail == null && _candidate == null)) {
            throw StateError('上次输出或资源清理尚未确认，不能继续播放');
          }
          if (!_wantsPlaying || intent != _playIntent || _disposed) return;
          for (final slot in _audibleOwners) {
            await _gain(slot, slot.gain);
          }
          await _all(_audibleOwners.map((slot) => slot.deck.play));
          if (!_wantsPlaying || intent != _playIntent || _disposed) {
            await _pauseOwnersBestEffort();
            return;
          }
          _tail?.resume(_elapsed());
        });
      } catch (_) {
        _wantsPlaying = false;
        await _pauseOwnersBestEffort();
        rethrow;
      }
    });
  }

  Iterable<_DeckSlot> get _audibleOwners sync* {
    yield _current;
    final tail = _tail;
    if (tail != null) yield tail.slot;
  }

  @override
  Future<void> pause() {
    _wantsPlaying = false;
    _playIntent++;
    _tail?.freeze(_elapsed());
    final candidate = _candidate;
    final stale = candidate != null && candidate.starting
        ? _takeCandidate()
        : null;
    // Calling each child now revokes delayed native resume intents before the
    // public command queue can be blocked by a start/settings operation.
    final pausing = _pauseOwners();
    unawaited(pausing.catchError((Object _) {}));
    return _enqueue(() async {
      await pausing;
      await _discardCandidate(stale);
    });
  }

  Future<void> _pauseOwners() async {
    // Await rather than returning Future<List<void>> through Future<void>:
    // callers attach void error handlers before the command queue reaches it.
    await Future.wait<void>([
      for (final slot in _slots.where((slot) => !slot.closed))
        Future<void>.sync(slot.deck.pause),
    ]);
  }

  Future<void> _pauseOwnersBestEffort() async {
    try {
      await _pauseOwners();
    } catch (_) {}
  }

  static Future<void> _all(Iterable<Future<void> Function()> actions) async {
    Object? first;
    StackTrace? trace;
    for (final action in actions.toList()) {
      try {
        await action();
      } catch (error, stack) {
        first ??= error;
        trace ??= stack;
      }
    }
    if (first != null) Error.throwWithStackTrace(first, trace!);
  }

  @override
  Future<void> seek(Duration position) {
    _generation++;
    final stale = _takeCandidate();
    return _enqueue(() async {
      _requireConfirmedSource();
      await _discardCandidate(stale);
      await _finishTail();
      await _gain(_current, 1);
      await _current.deck.seek(position);
    });
  }

  @override
  Future<void> stop() {
    _generation++;
    _playIntent++;
    _wantsPlaying = false;
    _occurrence = null;
    _confirmedSourceToken = null;
    _nativePlans.clear();
    final stale = _takeCandidate();
    final pausing = _pauseOwners();
    unawaited(pausing.catchError((Object _) {}));
    return _enqueue(() async {
      await pausing;
      await _discardCandidate(stale);
      await _finishTail();
      await _gain(_current, 0);
      await _current.deck.pause();
      await _current.deck.stop();
      _current.source = null;
      _publish(const PlaybackState(status: PlaybackStatus.idle));
    });
  }

  @override
  Future<void> setVolume(double volume) {
    if (!volume.isFinite) return Future.error(ArgumentError.value(volume));
    _volume = volume.clamp(0, 1);
    return _enqueue(() => _fanOut((deck) => deck.setVolume(_volume)));
  }

  @override
  Future<void> setMuted(bool muted) {
    _muted = muted;
    return _enqueue(() => _fanOut((deck) => deck.setMuted(_muted)));
  }

  Future<void> _fanOut(Future<void> Function(CrossfadeDeck) action) async {
    try {
      await _all(
        _slots
            .where((slot) => !slot.closed)
            .map(
              (slot) =>
                  () => action(slot.deck),
            ),
      );
    } catch (_) {
      await _pauseOwnersBestEffort();
      _wantsPlaying = false;
      rethrow;
    }
  }

  @override
  Future<void> setPlaybackRate(double rate) {
    PlaybackRates.validate(rate);
    return _enqueue(
      () => _settingsGate(() async {
        final slots = _slots.where((slot) => !slot.closed).toList();
        if (slots.any((slot) => !slot.deck.supportsPlaybackRate)) {
          throw UnsupportedError('当前播放器不支持倍速');
        }
        final previous = [for (final slot in slots) slot.deck.playbackRate];
        final tail = _tail;
        tail?.freeze(_elapsed());
        try {
          for (final slot in slots) {
            await slot.deck.setPlaybackRate(rate);
            if ((slot.deck.playbackRate - rate).abs() > 0.0001) {
              throw StateError('播放器倍速未确认');
            }
          }
          _rate = rate;
          _rateConfirmed = true;
          _publish(_lastState.copyWith(playbackRate: rate));
        } catch (error, stack) {
          var restored = true;
          for (var i = 0; i < slots.length; i++) {
            try {
              await slots[i].deck.setPlaybackRate(previous[i]);
              if ((slots[i].deck.playbackRate - previous[i]).abs() > 0.0001) {
                restored = false;
              }
            } catch (_) {
              restored = false;
            }
          }
          _rateConfirmed = restored;
          if (!restored) {
            _wantsPlaying = false;
            await _pauseOwnersBestEffort();
          }
          Error.throwWithStackTrace(error, stack);
        } finally {
          if (_wantsPlaying) tail?.resume(_elapsed());
        }
      }),
    );
  }

  @override
  Future<List<AudioOutputDeviceInfo>> listAudioDevices() =>
      _current.deck.listAudioDevices();
  @override
  Future<void> setAudioDevice(String deviceId) {
    // Output settings revoke queued successors without abandoning an unrelated
    // source load that may already be waiting for native confirmation.
    _settingsChanges++;
    final stale = _takeCandidate();
    final operation = _enqueue(() async {
      await _discardCandidate(stale);
      await _finishTail();
      await _current.deck.cancelPreparedNext();
      _nativePlans.clear();
      String? previous;
      try {
        previous = await _current.deck.readAudioDeviceId();
        await _applyDevice(_current, deviceId);
        _deviceId = deviceId;
        _outputConfirmed = true;
      } catch (error, stack) {
        var restored = false;
        if (previous != null) {
          try {
            await _applyDevice(_current, previous);
            _deviceId = previous;
            restored = true;
          } catch (_) {}
        }
        _outputConfirmed = restored;
        if (!restored) {
          _wantsPlaying = false;
          await _pauseOwnersBestEffort();
        }
        Error.throwWithStackTrace(error, stack);
      }
    });
    return operation.whenComplete(() {
      _settingsChanges--;
    });
  }

  Future<void> _applyDevice(_DeckSlot slot, String deviceId) async {
    final devices = await slot.deck.listAudioDevices();
    if (!devices.any((device) => device.id == deviceId)) {
      throw ArgumentError.value(deviceId, 'deviceId', 'Unknown audio device');
    }
    await slot.deck.setAudioDevice(deviceId);
    if (await slot.deck.readAudioDeviceId() != deviceId) {
      throw StateError('音频输出设备未确认');
    }
  }

  @override
  Future<void> setCrossfadeSettings(CrossfadeSettings settings) {
    settings.validate();
    // Settings replace successor permission, not the current source. Advancing
    // the source generation here would silently abandon an in-flight load.
    // Taking the candidate synchronously already revokes every late-start
    // check; block new plans until all queued settings changes have settled.
    _settingsChanges++;
    final stale = _takeCandidate();
    final operation = _enqueue(() async {
      await _discardCandidate(stale);
      await _finishTail();
      await _current.deck.cancelPreparedNext();
      _nativePlans.clear();
      _settings = settings;
    });
    return operation.whenComplete(() {
      _settingsChanges--;
    });
  }

  Future<void> _closeSlot(_DeckSlot slot) {
    if (slot.closed) return Future.value();
    final closing = slot.closing;
    if (closing != null) return closing;
    final operation = () async {
      if (!slot.nativeDisposed) {
        await slot.deck.dispose();
        slot.nativeDisposed = true;
      }
      // A successful owning-player disposal proves final retirement even if
      // event delivery failed. A failed dispose leaves the slot quarantined.
      for (final occurrence in slot.readers.values.toList()) {
        _publishRetirement(occurrence);
      }
      slot.readers.clear();
      for (final sub in slot.subscriptions) {
        await sub.cancel();
      }
      await onDeckDisposed?.call(slot.deck);
      slot.closed = true;
      _slots.remove(slot);
    }();
    slot.closing = operation;
    unawaited(
      operation.then<void>(
        (_) {},
        onError: (Object _, StackTrace _) {
          slot.closing = null;
        },
      ),
    );
    return operation;
  }

  @override
  Future<void> dispose() {
    final existing = _disposal;
    if (existing != null) return existing;
    _disposed = true;
    _wantsPlaying = false;
    _playIntent++;
    _generation++;
    _timer?.cancel();
    _candidate = null;
    final pausing = _pauseOwners();
    unawaited(pausing.catchError((Object _) {}));
    final disposal = () async {
      await pausing.catchError((Object _) {});
      await _operations;
      Object? first;
      StackTrace? trace;
      try {
        await _finishTail();
      } catch (error, stack) {
        first = error;
        trace = stack;
      }
      for (final slot in _slots.toList()) {
        try {
          await _closeSlot(slot);
        } catch (error, stack) {
          first ??= error;
          trace ??= stack;
        }
      }
      if (first != null) Error.throwWithStackTrace(first, trace!);
      await _states.close();
      await _transitions.close();
      await _retired.close();
      await _outgoing.close();
    }();
    _disposal = disposal;
    unawaited(
      disposal.then<void>(
        (_) {},
        onError: (Object _, StackTrace _) {
          _disposal = null;
        },
      ),
    );
    return disposal;
  }
}

final class _DeckSlot {
  _DeckSlot(this.deck);
  final CrossfadeDeck deck;
  final subscriptions = <StreamSubscription<Object?>>[];
  final readers = Map<Object, PlaybackOccurrence>.identity();
  PlaybackOccurrence? occurrence;
  PlaybackSource? source;
  PlaybackState state = const PlaybackState(status: PlaybackStatus.idle);
  bool configured = false;
  bool closed = false;
  bool nativeDisposed = false;
  double gain = 1;
  Future<void>? closing;
}

final class _CrossfadeCandidate {
  _CrossfadeCandidate(this.plan, this.generation, this.duration);
  final SuccessorPlan plan;
  final int generation;
  final Duration duration;
  final playing = Completer<void>();
  _DeckSlot? slot;
  bool armed = false;
  bool starting = false;
  bool failed = false;
  bool handedToDeck = false;
}

final class _OutgoingTail {
  _OutgoingTail({
    required this.slot,
    required this.occurrence,
    required this.duration,
    required this.accumulated,
    required this.resumedAt,
  });
  final _DeckSlot slot;
  final PlaybackOccurrence occurrence;
  final Duration duration;
  Duration accumulated;
  Duration? resumedAt;
  bool completed = false;
  bool retirementFailed = false;

  Duration elapsed(Duration now) =>
      accumulated + (resumedAt == null ? Duration.zero : now - resumedAt!);
  void freeze(Duration now) {
    accumulated = elapsed(now);
    resumedAt = null;
  }

  void resume(Duration now) {
    resumedAt ??= now;
  }
}
