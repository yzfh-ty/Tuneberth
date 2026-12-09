import 'dart:async';

import '../../library/domain/music_track.dart';
import '../domain/playback_engine.dart';
import '../domain/system_media_health.dart';
import '../domain/system_media_session.dart';

/// Owns the one process-wide OS session while player graphs come and go.
/// A retired graph cannot close the real handler or retain working controls.
final class SystemMediaSessionHost {
  SystemMediaSessionHost({required this._session});

  final SystemMediaSession _session;
  SystemMediaSessionLease? _lease;
  int _generation = 0;
  bool _closed = false;
  bool _delegateDisposalAttempted = false;
  bool _delegateClosed = false;
  Future<void>? _closing;

  /// Reserves the only graph slot synchronously, including a dormant candidate.
  /// An unconfirmed retirement must be retried before another graph can bind.
  Future<SystemMediaSessionLease> acquire({bool activate = true}) async {
    if (_closed) throw StateError('系统媒体宿主已关闭');
    if (_lease != null) throw StateError('上一播放器的系统媒体控制尚未释放');
    final lease = SystemMediaSessionLease._(this, ++_generation);
    _lease = lease;
    if (activate) {
      try {
        await lease.activate();
      } catch (error, stack) {
        try {
          await lease.dispose();
        } catch (_) {
          // Retain an uncertain lease; a second graph cannot replace it.
        }
        Error.throwWithStackTrace(error, stack);
      }
    }
    return lease;
  }

  /// Process shutdown, rather than graph replacement, owns real disposal.
  Future<void> close() {
    final existing = _closing;
    if (existing != null) return existing;
    _closed = true;
    if (_delegateClosed) return _closing = Future.value();
    final completion = Completer<void>();
    _closing = completion.future;
    // Calling dispose here fences controls before close's first await.
    final retirement = _lease?.dispose();
    unawaited(() async {
      Object? failure;
      StackTrace? failureStack;
      try {
        await retirement;
      } catch (error, stack) {
        failure = error;
        failureStack = stack;
      }
      try {
        _delegateDisposalAttempted = true;
        await _session.dispose();
        _delegateClosed = true;
        _lease = null;
      } catch (error, stack) {
        failure ??= error;
        failureStack ??= stack;
      }
      if (failure != null) {
        _closing = null;
        completion.completeError(failure, failureStack);
      } else {
        completion.complete();
      }
    }());
    return completion.future;
  }
}

/// A graph-local view of the process session. Disposal revokes and drains this
/// generation, leaving the underlying AudioService handler available to reuse.
final class SystemMediaSessionLease
    implements
        SystemMediaSession,
        SystemMediaDiagnostics,
        SystemMediaSettingsPublisher {
  SystemMediaSessionLease._(this._host, this.generation) {
    final diagnostics = _diagnostics;
    if (diagnostics != null) {
      _healthSubscription = diagnostics.healthChanges.listen(
        (health) {
          if (_accepting) _healthChanges.add(health);
        },
        onError: (Object error, StackTrace stack) {
          if (_accepting) _healthChanges.addError(error, stack);
        },
      );
    }
  }

  final SystemMediaSessionHost _host;
  final int generation;
  final _healthChanges = StreamController<SystemMediaHealth>.broadcast();
  final _controlsInFlight = <Future<void>>{};
  StreamSubscription<SystemMediaHealth>? _healthSubscription;
  SystemMediaControls? _controls;
  Future<void> _publicationTail = Future.value();
  Future<void>? _retirement;
  bool _active = false;
  bool _bindingAttempted = false;
  bool _retiring = false;
  bool _retired = false;

  bool get _accepting =>
      _active && !_retiring && !_host._closed && identical(_host._lease, this);

  SystemMediaDiagnostics? get _diagnostics {
    final session = _host._session;
    return session is SystemMediaDiagnostics
        ? session as SystemMediaDiagnostics
        : null;
  }

  /// Dormant candidates bind controls locally but publish no session state.
  /// The caller publishes its actual current snapshot after activation.
  Future<void> activate() async {
    if (_retiring || _host._closed || !identical(_host._lease, this)) {
      throw StateError('播放器系统媒体权限已撤销');
    }
    if (_active) return;
    _active = true;
    try {
      _bindNativeControls();
    } catch (_) {
      _active = false;
      rethrow;
    }
  }

  @override
  void bindControls(SystemMediaControls controls) {
    if (_retiring || _host._closed || !identical(_host._lease, this)) return;
    _controls = controls;
    if (_active) _bindNativeControls();
  }

  void _bindNativeControls() {
    final controls = _controls;
    _bindingAttempted = true;
    _host._session.bindControls(
      controls == null
          ? _silentControls
          : SystemMediaControls(
              play: () => _control(controls, controls.play),
              pause: () => _control(controls, controls.pause),
              stop: () => _control(controls, controls.stop),
              next: () => _control(controls, controls.next),
              previous: () => _control(controls, controls.previous),
              seek: (position) =>
                  _control(controls, () => controls.seek(position)),
              skipToQueueItem: (index) =>
                  _control(controls, () => controls.skipToQueueItem(index)),
              setPlaybackRate: controls.setPlaybackRate == null
                  ? null
                  : (rate) => _control(
                      controls,
                      () => controls.setPlaybackRate!(rate),
                    ),
              setVolume: controls.setVolume == null
                  ? null
                  : (volume) => _control(
                      controls,
                      () => controls.setVolume!(volume),
                      requireActive: true,
                    ),
              setLoopMode: controls.setLoopMode == null
                  ? null
                  : (mode) => _control(
                      controls,
                      () => controls.setLoopMode!(mode),
                      requireActive: true,
                    ),
              setShuffle: controls.setShuffle == null
                  ? null
                  : (enabled) => _control(
                      controls,
                      () => controls.setShuffle!(enabled),
                      requireActive: true,
                    ),
            ),
    );
  }

  Future<void> _control(
    SystemMediaControls controls,
    Future<void> Function() action, {
    bool requireActive = false,
  }) {
    if (!_accepting || !identical(_controls, controls)) {
      return requireActive
          ? Future.error(StateError('系统媒体设置权限已撤销'))
          : Future.value();
    }
    final settled = Completer<void>();
    // Register before action can synchronously reenter dispose or publication.
    _controlsInFlight.add(settled.future);
    return Future<void>.sync(action).whenComplete(() {
      _controlsInFlight.remove(settled.future);
      settled.complete();
    });
  }

  Future<void> _publish(Future<void> Function() action) {
    if (!_accepting) return Future.value();
    // Work accepted before revocation completes in order before final clearing.
    // An earlier failure cannot prevent later current snapshots or retirement.
    final operation = _publicationTail.then((_) => action());
    _publicationTail = operation.then<void>((_) {}, onError: (Object _) {});
    return operation;
  }

  @override
  Future<void> updateMetadata(MusicTrack? track) =>
      _publish(() => _host._session.updateMetadata(track));

  @override
  Future<void> updateQueueMetadata(List<MusicTrack> tracks, int currentIndex) {
    if (!_accepting) return Future.value();
    final snapshot = List<MusicTrack>.unmodifiable(tracks);
    return _publish(
      () => _host._session.updateQueueMetadata(snapshot, currentIndex),
    );
  }

  @override
  Future<void> updatePlaybackState(
    PlaybackState state, {
    bool canGoNext = false,
    bool canGoPrevious = false,
  }) => _publish(
    () => _host._session.updatePlaybackState(
      state,
      canGoNext: canGoNext,
      canGoPrevious: canGoPrevious,
    ),
  );

  @override
  Future<void> updatePlaybackSettings(SystemMediaPlaybackSettings settings) =>
      _publish(() async {
        final session = _host._session;
        if (session is SystemMediaSettingsPublisher) {
          await (session as SystemMediaSettingsPublisher)
              .updatePlaybackSettings(settings);
        }
      });

  static const _closedHealth = SystemMediaHealth(
    status: SystemMediaStatus.closed,
    message: '此播放器的系统媒体控制已释放。',
  );

  @override
  SystemMediaHealth get health => _retiring || _host._closed
      ? _closedHealth
      : _diagnostics?.health ??
            const SystemMediaHealth(
              status: SystemMediaStatus.unconfirmed,
              message: '系统媒体控制尚未连接。',
            );

  @override
  Stream<SystemMediaHealth> get healthChanges => _healthChanges.stream;

  @override
  Future<void> reconnect() => _publish(() async {
    await _diagnostics?.reconnect();
  });

  @override
  Future<void> republishLatest() => _publish(() async {
    await _diagnostics?.republishLatest();
  });

  @override
  Future<void> dispose() {
    final existing = _retirement;
    if (existing != null) return existing;
    if (_retired) return Future.value();
    final completion = Completer<void>();
    _retirement = completion.future;
    if (!_retiring) {
      // Old native callbacks already holding a proxy become inert immediately.
      _retiring = true;
      _active = false;
      _controls = null;
      _healthChanges.add(_closedHealth);
      // A paused diagnostics consumer must not prevent physical native drain.
      unawaited(_healthChanges.close());
    }
    unawaited(() async {
      try {
        Object? failure;
        StackTrace? failureStack;
        try {
          await _healthSubscription?.cancel();
          _healthSubscription = null;
        } catch (error, stack) {
          failure = error;
          failureStack = stack;
        }
        while (true) {
          final publications = _publicationTail;
          await Future.wait([publications, ..._controlsInFlight]);
          if (identical(publications, _publicationTail) &&
              _controlsInFlight.isEmpty) {
            break;
          }
        }
        try {
          // A final process disposal may already have closed native subjects
          // before reporting failure. Retry physical drain/cancellation, but
          // never publish into those subjects again after disposal commenced.
          if (_bindingAttempted && !_host._delegateDisposalAttempted) {
            await _clearNative();
          }
        } catch (error, stack) {
          failure ??= error;
          failureStack ??= stack;
        }
        if (failure != null) Error.throwWithStackTrace(failure, failureStack!);
        _retired = true;
        if (identical(_host._lease, this)) _host._lease = null;
        completion.complete();
      } catch (error, stack) {
        // A failed clear is not proof of retirement. Keep the reservation and
        // allow only an explicit retry of this exact lease's disposal.
        _retirement = null;
        completion.completeError(error, stack);
      }
    }());
    return completion.future;
  }

  Future<void> _clearNative() async {
    Object? failure;
    StackTrace? failureStack;
    Future<void> clear(FutureOr<void> Function() action) async {
      try {
        await Future<void>.sync(action);
      } catch (error, stack) {
        failure ??= error;
        failureStack ??= stack;
      }
    }

    await clear(() => _host._session.bindControls(_silentControls));
    await clear(() async {
      final session = _host._session;
      if (session is SystemMediaSettingsPublisher) {
        await (session as SystemMediaSettingsPublisher).updatePlaybackSettings(
          SystemMediaPlaybackSettings.inactive,
        );
      }
    });
    await clear(() => _host._session.updateMetadata(null));
    await clear(() => _host._session.updateQueueMetadata(const [], -1));
    await clear(
      () => _host._session.updatePlaybackState(
        const PlaybackState(status: PlaybackStatus.idle),
      ),
    );
    if (failure != null) Error.throwWithStackTrace(failure!, failureStack!);
  }
}

final _silentControls = SystemMediaControls(
  play: () async {},
  pause: () async {},
  stop: () async {},
  next: () async {},
  previous: () async {},
  seek: (_) async {},
  skipToQueueItem: (_) async {},
);
