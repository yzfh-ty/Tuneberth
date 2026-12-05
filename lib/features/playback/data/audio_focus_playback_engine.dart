import 'dart:async';

import '../domain/audio_focus_session.dart';
import '../domain/crossfade_control.dart';
import '../domain/playback_engine.dart';
import '../domain/playback_source.dart';
import '../domain/playback_transition.dart';

/// Adds audio focus without coupling the player or coordinator to a plugin.
///
/// Temporary system interruptions retain the focus request so a later focus
/// gain can resume. Manual pause/stop and unplugged headphones cancel that
/// intent immediately, including while a focus request is still pending.
final class AudioFocusPlaybackEngine
    implements
        PlaybackEngine,
        PlaybackRateControl,
        SuccessorPlaybackControl,
        CrossfadeControl {
  AudioFocusPlaybackEngine({required this._engine, required this._session}) {
    _transitionSubscription = _successor?.transitions.listen((transition) {
      if (_disposed) return;
      if (_activeTrackId != transition.fromOccurrence.trackId) return;
      // Identity is committed before the successor emits any timeline state.
      // Keep the one existing focus request across a native queue boundary.
      _activeTrackId = transition.toOccurrence.trackId;
      _transitions.add(transition);
    });
    _engineSubscription = _engine.states.listen(_onEngineState);
    _interruptionSubscription = _session.interruptions.listen(_onInterruption);
    _noisySubscription = _session.becomingNoisy.listen((_) {
      if (!_disposed) _automatically(pause);
    });
  }

  final PlaybackEngine _engine;
  final AudioFocusSession _session;
  final _states = StreamController<PlaybackState>.broadcast();
  final _transitions = StreamController<PlaybackTransition>.broadcast(
    sync: true,
  );
  StreamSubscription<PlaybackTransition>? _transitionSubscription;
  late final StreamSubscription<PlaybackState> _engineSubscription;
  late final StreamSubscription<AudioFocusInterruption>
  _interruptionSubscription;
  late final StreamSubscription<void> _noisySubscription;
  PlaybackState _lastState = const PlaybackState(status: PlaybackStatus.idle);
  Future<void> _pending = Future<void>.value();
  Future<void>? _disposal;
  int _intentVersion = 0;
  String? _activeTrackId;
  bool _wantsPlaying = false;
  bool _requestingPlay = false;
  bool _interrupted = false;
  bool _resumeAfterInterruption = false;
  bool _disposed = false;

  @override
  // A synchronous identity commit can overtake already forwarded async states.
  // Recheck at delivery as well as before processing native callbacks below.
  Stream<PlaybackState> get states =>
      _states.stream.where(_isCurrentOccurrence);

  SuccessorPlaybackControl? get _successor =>
      _engine is SuccessorPlaybackControl
      ? _engine as SuccessorPlaybackControl
      : null;

  CrossfadeControl? get _crossfade =>
      _engine is CrossfadeControl ? _engine as CrossfadeControl : null;

  @override
  CrossfadeSettings get crossfadeSettings =>
      _crossfade?.crossfadeSettings ?? const CrossfadeSettings();

  @override
  CrossfadeCapability get crossfadeCapability =>
      _crossfade?.crossfadeCapability ?? CrossfadeCapability.unsupported;

  @override
  Duration get successorPreparationLeadTime =>
      _crossfade?.successorPreparationLeadTime ?? const Duration(seconds: 15);

  @override
  Stream<OutgoingPlaybackEnded> get outgoingPlaybackEnded =>
      _crossfade?.outgoingPlaybackEnded ?? const Stream.empty();

  @override
  Future<void> setCrossfadeSettings(CrossfadeSettings settings) {
    final control = _crossfade;
    if (_disposed || control == null) {
      return Future.error(UnsupportedError('当前播放引擎不支持交叉淡化'));
    }
    return _enqueue(() => control.setCrossfadeSettings(settings));
  }

  @override
  Future<void> finishOutgoingPlayback() =>
      _crossfade?.finishOutgoingPlayback() ?? Future.value();

  @override
  SuccessorCapability get successorCapability =>
      _successor?.successorCapability ?? SuccessorCapability.unsupported;

  @override
  PlaybackOccurrence? get currentOccurrence => _successor?.currentOccurrence;

  @override
  Stream<PlaybackTransition> get transitions => _transitions.stream;

  @override
  Future<PreparedSuccessor> prepareNext(SuccessorPlan plan) {
    final successor = _successor;
    if (_disposed || successor == null || !_wantsPlaying) {
      return Future.error(StateError('当前播放意图不允许提前准备下一首'));
    }
    return successor.prepareNext(plan);
  }

  @override
  Future<void> cancelPreparedNext([Object? planToken]) =>
      _successor?.cancelPreparedNext(planToken) ?? Future.value();

  Future<void> _revokeSuccessor() {
    final cleanup = Future<void>.sync(cancelPreparedNext);
    // The intent queue may be waiting for system focus. Observe a fast native
    // failure now; the queued pause/stop still receives that same failure.
    unawaited(cleanup.catchError((Object _, StackTrace _) {}));
    return cleanup;
  }

  // Older engines may omit tokens; keep their existing track-ID behavior.
  bool _isCurrentOccurrence(PlaybackState state) =>
      state.occurrenceToken == null ||
      identical(state.occurrenceToken, currentOccurrence?.token);

  void _onEngineState(PlaybackState state) {
    if (_disposed || !_isCurrentOccurrence(state)) return;
    if (state.trackId != null &&
        _activeTrackId != null &&
        state.trackId != _activeTrackId) {
      return;
    }
    _lastState = state;
    _states.add(state);
    if (state.status == PlaybackStatus.completed ||
        state.status == PlaybackStatus.error) {
      final version = _intentVersion;
      _wantsPlaying = false;
      _resumeAfterInterruption = false;
      _automatically(
        () => _enqueue(() async {
          if (!_isCurrentOccurrence(state)) return;
          // A successor may already be loading or waiting to play. Its focus
          // must not be released by a terminal event from the previous intent.
          if (version == _intentVersion || !_wantsPlaying) {
            await _session.abandonFocus();
          }
        }),
      );
    }
  }

  Future<void> _enqueue(Future<void> Function() action) {
    final next = _pending.then((_) async {
      if (!_disposed) await action();
    });
    // Keep later commands usable after one command fails, while returning the
    // original error to the caller of that command.
    _pending = next.catchError((Object _, StackTrace _) {});
    return next;
  }

  void _automatically(Future<void> Function() action) {
    unawaited(
      action().catchError((Object error, StackTrace _) {
        if (!_disposed) {
          _resumeAfterInterruption = false;
          _states.add(
            _lastState.copyWith(
              status: PlaybackStatus.error,
              errorMessage: error.toString(),
            ),
          );
        }
      }),
    );
  }

  void _onInterruption(AudioFocusInterruption event) {
    if (_disposed) return;
    if (event.begin) {
      if (!_interrupted) {
        _resumeAfterInterruption =
            event.canResume &&
            _wantsPlaying &&
            (_requestingPlay ||
                _lastState.status == PlaybackStatus.playing ||
                _lastState.status == PlaybackStatus.loading);
      } else if (!event.canResume) {
        _resumeAfterInterruption = false;
      }
      _intentVersion++;
      _interrupted = true;
      if (!event.canResume) _wantsPlaying = false;
      final cleanup = _revokeSuccessor();
      _automatically(
        () => _enqueue(() async {
          try {
            await _engine.pause();
          } finally {
            await cleanup;
          }
        }),
      );
    } else {
      final resume =
          _interrupted &&
          event.canResume &&
          _resumeAfterInterruption &&
          _wantsPlaying;
      _interrupted = false;
      _resumeAfterInterruption = false;
      if (resume) {
        final version = _intentVersion;
        _automatically(() => _enqueue(() => _playWithFocus(version)));
      }
    }
  }

  @override
  Future<void> load(
    PlaybackSource source, {
    Duration position = Duration.zero,
  }) {
    final version = ++_intentVersion;
    _activeTrackId = source.trackId;
    _wantsPlaying = false;
    _resumeAfterInterruption = false;
    return _enqueue(() async {
      try {
        await _engine.load(source, position: position);
      } catch (_) {
        if (version == _intentVersion) {
          _wantsPlaying = false;
          _resumeAfterInterruption = false;
        }
        // This action precedes any newer play in the same serial queue, so
        // releasing the old source's focus cannot cancel the successor's focus.
        await _session.abandonFocus();
        rethrow;
      }
    });
  }

  @override
  Future<void> play() {
    final version = ++_intentVersion;
    _wantsPlaying = true;
    _interrupted = false;
    _resumeAfterInterruption = false;
    return _enqueue(() => _playWithFocus(version));
  }

  Future<void> _playWithFocus(int version) async {
    if (!_wantsPlaying || version != _intentVersion || _disposed) return;
    _requestingPlay = true;
    try {
      if (!await _session.requestFocus()) {
        if (_disposed || version != _intentVersion || !_wantsPlaying) return;
        _wantsPlaying = false;
        throw StateError('系统未授予音频焦点，暂时无法播放');
      }
      if (_disposed ||
          version != _intentVersion ||
          !_wantsPlaying ||
          _interrupted) {
        // A temporary interruption must keep its focus request to receive gain.
        if (!_interrupted || !_resumeAfterInterruption) {
          await _session.abandonFocus();
        }
        return;
      }
      try {
        await _engine.play();
      } catch (_) {
        _wantsPlaying = false;
        await _session.abandonFocus();
        rethrow;
      }
    } finally {
      _requestingPlay = false;
    }
  }

  @override
  Future<void> pause() {
    _intentVersion++;
    _wantsPlaying = false;
    _resumeAfterInterruption = false;
    final cleanup = _revokeSuccessor();
    return _enqueue(() async {
      try {
        await _engine.pause();
      } finally {
        try {
          await cleanup;
        } finally {
          await _session.abandonFocus();
        }
      }
    });
  }

  @override
  Future<void> stop() {
    _intentVersion++;
    _wantsPlaying = false;
    _resumeAfterInterruption = false;
    final cleanup = _revokeSuccessor();
    return _enqueue(() async {
      try {
        await _engine.stop();
      } finally {
        try {
          await cleanup;
        } finally {
          await _session.abandonFocus();
        }
      }
    });
  }

  @override
  Future<void> seek(Duration position) => _engine.seek(position);

  @override
  Future<void> setVolume(double volume) => _engine.setVolume(volume);

  @override
  Future<void> setMuted(bool muted) => _engine.setMuted(muted);

  @override
  Future<List<AudioOutputDeviceInfo>> listAudioDevices() =>
      _engine.listAudioDevices();

  @override
  Future<void> setAudioDevice(String deviceId) =>
      _engine.setAudioDevice(deviceId);

  @override
  bool get supportsPlaybackRate =>
      _engine is PlaybackRateControl &&
      (_engine as PlaybackRateControl).supportsPlaybackRate;

  @override
  double get playbackRate =>
      supportsPlaybackRate ? (_engine as PlaybackRateControl).playbackRate : 1;

  @override
  Future<void> setPlaybackRate(double rate) {
    if (!supportsPlaybackRate) {
      return Future.error(UnsupportedError('当前播放引擎不支持倍速'));
    }
    PlaybackRates.validate(rate);
    return _enqueue(
      () => (_engine as PlaybackRateControl).setPlaybackRate(rate),
    );
  }

  @override
  Future<void> dispose() => _disposal ??= _dispose();

  Future<void> _dispose() async {
    _disposed = true;
    _intentVersion++;
    _wantsPlaying = false;
    _resumeAfterInterruption = false;
    await Future.wait([
      _engineSubscription.cancel(),
      if (_transitionSubscription != null) _transitionSubscription!.cancel(),
      _interruptionSubscription.cancel(),
      _noisySubscription.cancel(),
    ]);
    await _pending;
    try {
      await _session.abandonFocus();
    } finally {
      try {
        await _engine.dispose();
      } finally {
        await _states.close();
        await _transitions.close();
      }
    }
  }
}
