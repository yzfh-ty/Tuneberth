import 'dart:async';

import 'package:audio_service_platform_interface/audio_service_platform_interface.dart';
import 'package:flutter/services.dart';

import '../domain/system_media_health.dart';
import '../domain/system_media_session.dart';

/// The process-lifetime platform seen by audio_service's single set of observers.
///
/// Native connectivity and audio playback have separate lifetimes. In
/// particular, a failed native configure must not force another AudioService
/// initialization, and a Dart timeout must never be mistaken for cancellation.
final class RecoverableAudioServicePlatform extends AudioServicePlatform
    implements
        SystemMediaDiagnostics,
        SystemMediaSettingsPublisher,
        SystemMediaSettingsControlHost {
  RecoverableAudioServicePlatform({
    required this.platform,
    required this.delegateFactory,
    this.closeDelegate,
    this.operationTimeout = const Duration(seconds: 5),
  }) {
    if (operationTimeout <= Duration.zero) {
      throw ArgumentError.value(operationTimeout, 'operationTimeout');
    }
  }

  static const metadataRevisionKey = 'tuneberth.mediaRevision';
  static const queueRevisionKey = 'tuneberth.queueRevision';

  final SystemMediaPlatform platform;
  final Duration operationTimeout;
  final AudioServicePlatform Function(void Function(Object, StackTrace) onError)
  delegateFactory;
  final Future<void> Function(AudioServicePlatform)? closeDelegate;
  final _healthController = StreamController<SystemMediaHealth>.broadcast(
    sync: true,
  );
  final _pending = <Future<void>>{};
  final _delegates = <AudioServicePlatform>[];
  final _delegateCloses = <AudioServicePlatform, Future<void>>{};

  SystemMediaHealth _health = const SystemMediaHealth(
    status: SystemMediaStatus.initializing,
    message: '正在连接系统媒体控制',
  );
  AudioServicePlatform? _delegate;
  AudioHandlerCallbacks? _callbacks;
  SystemMediaControls? _settingsControls;
  ConfigureRequest? _configuration;
  Future<void>? _initialConfiguration;
  Future<void>? _reconnecting;
  Future<void>? _republishing;
  Future<void>? _draining;
  Future<void>? _closing;
  Future<void> _nativeTail = Future.value();
  bool _closed = false;
  bool _configured = false;
  bool _suspended = false;
  bool _timedOut = false;
  bool _recovering = false;
  int _generation = 0;
  int? _delegateErrorGeneration;
  int _snapshotVersion = 0;

  bool _hasMetadataExpectation = false;
  String? _expectedMetadataId;
  int? _expectedMetadataRevision;
  bool _hasQueueExpectation = false;
  List<String> _expectedQueueIds = const [];
  int? _expectedQueueRevision;
  DateTime? _expectedStateTime;

  SetQueueRequest? _queue;
  SetMediaItemRequest? _metadata;
  SetStateRequest? _state;
  SetAndroidPlaybackInfoRequest? _playbackInfo;
  SystemMediaPlaybackSettings? _playbackSettings;
  int _settingsVersion = 0;
  int _sentSettingsVersion = -1;
  int _queueVersion = 0;
  int _metadataVersion = 0;
  int _stateVersion = 0;
  int _infoVersion = 0;
  int _stopVersion = 0;
  int _sentQueueVersion = -1;
  int _sentMetadataVersion = -1;
  int _sentStateVersion = -1;
  int _sentInfoVersion = -1;
  int _sentStopVersion = 0;

  @override
  SystemMediaHealth get health => _health;

  @override
  Stream<SystemMediaHealth> get healthChanges => _healthController.stream;

  /// Called synchronously before adding to the handler's asynchronous subject.
  /// The epoch also rejects old artwork when the same song is played again.
  void expectMetadata(String? id, int revision) {
    if (_closed) return;
    _hasMetadataExpectation = true;
    _expectedMetadataId = id;
    _expectedMetadataRevision = revision;
    if (_metadata != null && !_acceptsMetadata(_metadata!)) _metadata = null;
    _snapshotVersion++;
  }

  void expectQueue(List<String> ids, int revision) {
    if (_closed) return;
    _hasQueueExpectation = true;
    _expectedQueueIds = List.unmodifiable(ids);
    _expectedQueueRevision = revision;
    if (_queue != null && !_acceptsQueue(_queue!)) _queue = null;
    _snapshotVersion++;
  }

  void expectPlaybackState(DateTime updateTime) {
    if (_closed) return;
    _expectedStateTime = updateTime;
    if (_state?.state.updateTime != updateTime) _state = null;
    _snapshotVersion++;
  }

  bool _acceptsMetadata(SetMediaItemRequest request) =>
      !_hasMetadataExpectation ||
      (_expectedMetadataId != null &&
          request.mediaItem.id == _expectedMetadataId &&
          request.mediaItem.extras?[metadataRevisionKey] ==
              _expectedMetadataRevision);

  bool _acceptsQueue(SetQueueRequest request) {
    if (!_hasQueueExpectation) return true;
    final items = request.queue;
    if (items.length != _expectedQueueIds.length) return false;
    for (var i = 0; i < items.length; i++) {
      if (items[i].id != _expectedQueueIds[i] ||
          items[i].extras?[queueRevisionKey] != _expectedQueueRevision) {
        return false;
      }
    }
    return true;
  }

  bool get _expectsUnobservedSnapshot =>
      (_hasQueueExpectation && _queue == null) ||
      (_hasMetadataExpectation &&
          _expectedMetadataId != null &&
          _metadata == null) ||
      (_expectedStateTime != null && _state == null);

  bool get _currentStateIsIdle =>
      _state?.state.processingState == AudioProcessingStateMessage.idle ||
      (_expectedStateTime == null && _state == null);

  bool get _canPublishState =>
      !_expectsUnobservedSnapshot &&
      !(_hasMetadataExpectation &&
          _expectedMetadataId == null &&
          _state?.state.processingState != AudioProcessingStateMessage.idle);

  @override
  void setHandlerCallbacks(AudioHandlerCallbacks callbacks) {
    if (_closed) return;
    final existing = _callbacks;
    if (existing != null && !identical(existing, callbacks)) {
      throw StateError('System media callbacks have already been installed');
    }
    if (existing != null) return;
    _callbacks = callbacks;
    // configure creates and binds the delegate exactly once. Linux reconnects
    // bind a new guarded view of this same callback owner.
    final delegate = _delegate;
    final generation = _generation;
    if (delegate != null) {
      delegate.setHandlerCallbacks(
        _GuardedCallbacks(
          () => _isCurrent(generation) && _configured && !_suspended
              ? callbacks
              : null,
        ),
      );
    }
  }

  @override
  void bindPlaybackSettingsControls(SystemMediaControls controls) {
    if (_closed) return;
    _settingsControls = controls;
    final delegate = _delegate;
    if (delegate is SystemMediaSettingsControlHost) {
      (delegate as SystemMediaSettingsControlHost).bindPlaybackSettingsControls(
        _guardSettingsControls(controls, _generation),
      );
    }
  }

  SystemMediaControls _guardSettingsControls(
    SystemMediaControls controls,
    int generation,
  ) {
    Future<void> run(Future<void> Function() action) {
      if (!_isCurrent(generation) ||
          !_configured ||
          _suspended ||
          !identical(_settingsControls, controls)) {
        return Future.error(StateError('系统媒体设置控制已退休'));
      }
      return Future<void>.sync(action);
    }

    return SystemMediaControls(
      play: controls.play,
      pause: controls.pause,
      stop: controls.stop,
      next: controls.next,
      previous: controls.previous,
      seek: controls.seek,
      skipToQueueItem: controls.skipToQueueItem,
      setVolume: controls.setVolume == null
          ? null
          : (value) => run(() => controls.setVolume!(value)),
      setLoopMode: controls.setLoopMode == null
          ? null
          : (mode) => run(() => controls.setLoopMode!(mode)),
      setShuffle: controls.setShuffle == null
          ? null
          : (enabled) => run(() => controls.setShuffle!(enabled)),
    );
  }

  @override
  Future<void> configure(ConfigureRequest request) {
    if (_closed) return Future.value();
    _configuration ??= request;
    return _initialConfiguration ??= _configureNewDelegate();
  }

  Future<void> _configureNewDelegate() async {
    if (_closed) return;
    final request = _configuration;
    if (request == null) return;
    final generation = ++_generation;
    _configured = false;
    _suspended = false;
    _timedOut = false;
    _recovering = true;
    AudioServicePlatform? delegate;
    try {
      delegate = delegateFactory((error, stack) {
        if (_isCurrent(generation)) {
          _delegateErrorGeneration = generation;
          _recordFailure(error, stack, connectionFailure: !_configured);
        }
      });
      _delegate = delegate;
      _delegates.add(delegate);
      final settingsControls = _settingsControls;
      if (settingsControls != null &&
          delegate is SystemMediaSettingsControlHost) {
        (delegate as SystemMediaSettingsControlHost)
            .bindPlaybackSettingsControls(
              _guardSettingsControls(settingsControls, generation),
            );
      }
      final callbacks = _callbacks;
      if (callbacks != null) {
        delegate.setHandlerCallbacks(
          _GuardedCallbacks(
            () => _isCurrent(generation) && _configured && !_suspended
                ? callbacks
                : null,
          ),
        );
      }
      var configurationTimedOut = false;
      final native = _track(Future.sync(() => delegate!.configure(request)));
      // Timeout does not cancel this native Future. A same-generation late
      // success may finish the original connection; it never starts another.
      unawaited(
        native.then<void>(
          (_) {
            if (configurationTimedOut && _isCurrent(generation)) {
              unawaited(_configurationSucceeded(generation));
            }
          },
          onError: (Object error, StackTrace stack) {
            if (configurationTimedOut && _isCurrent(generation)) {
              _recordFailure(error, stack, connectionFailure: true);
            }
          },
        ),
      );
      try {
        await native.timeout(operationTimeout);
      } on TimeoutException {
        configurationTimedOut = true;
        rethrow;
      }
      if (_isCurrent(generation)) await _configurationSucceeded(generation);
    } catch (error, stack) {
      if (_isCurrent(generation)) {
        _recordFailure(error, stack, connectionFailure: true);
      }
    }
  }

  Future<void> _configurationSucceeded(int generation) async {
    if (!_isCurrent(generation) || _delegateErrorGeneration == generation) {
      return;
    }
    _configured = true;
    _suspended = false;
    _timedOut = false;
    _recovering = true;
    _resetPublishedVersions();
    await _flushLatest();
  }

  bool _isCurrent(int generation) => !_closed && generation == _generation;

  Future<void> _track(Future<void> native) {
    // Plugins may return SynchronousFuture: its then callback runs before then
    // returns. Allocate and register the settlement owner before subscribing,
    // rather than referring to a late variable initialized by native.then().
    final settlement = Completer<void>();
    final settled = settlement.future;
    _pending.add(settled);
    void completeSettlement() {
      _pending.remove(settled);
      settlement.complete();
    }

    unawaited(
      native.then<void>(
        (_) => completeSettlement(),
        onError: (Object _, StackTrace _) => completeSettlement(),
      ),
    );
    return native;
  }

  Future<void> _invoke(
    int generation,
    Future<void> Function(AudioServicePlatform) action, {
    bool Function()? isCurrentRequest,
  }) async {
    final delegate = _delegate;
    if (!_isCurrent(generation) || delegate == null) return;
    final native = _nativeTail.then<void>((_) async {
      if (!_isCurrent(generation) ||
          _suspended ||
          (isCurrentRequest != null && !isCurrentRequest())) {
        return;
      }
      await action(delegate);
    });
    _nativeTail = native.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    await _track(native).timeout(operationTimeout);
  }

  @override
  Future<void> setQueue(SetQueueRequest request) {
    if (_closed || !_acceptsQueue(request)) return Future.value();
    _queue = SetQueueRequest(queue: List.unmodifiable(request.queue));
    _queueVersion++;
    _snapshotVersion++;
    return _flushLatest();
  }

  @override
  Future<void> setMediaItem(SetMediaItemRequest request) {
    if (_closed || !_acceptsMetadata(request)) return Future.value();
    _metadata = request;
    _metadataVersion++;
    _snapshotVersion++;
    return _flushLatest();
  }

  @override
  Future<void> setState(SetStateRequest request) {
    if (_closed ||
        (_expectedStateTime != null &&
            request.state.updateTime != _expectedStateTime)) {
      return Future.value();
    }
    _state = request;
    _stateVersion++;
    if (_currentStateIsIdle) _stopVersion++;
    _snapshotVersion++;
    return _flushLatest();
  }

  @override
  Future<void> stopService(StopServiceRequest request) {
    if (_closed || !_currentStateIsIdle) return Future.value();
    // audio_service can deliver this after a newer playing state. The worker
    // checks the current state again immediately before the native clear.
    _stopVersion++;
    _snapshotVersion++;
    return _flushLatest();
  }

  @override
  Future<void> setAndroidPlaybackInfo(SetAndroidPlaybackInfoRequest request) {
    if (_closed) return Future.value();
    _playbackInfo = request;
    _infoVersion++;
    _snapshotVersion++;
    return _flushLatest();
  }

  @override
  Future<void> updatePlaybackSettings(SystemMediaPlaybackSettings settings) {
    if (_closed) return Future.value();
    if (!settings.volume.isFinite ||
        settings.volume < 0 ||
        settings.volume > 1) {
      return Future.error(ArgumentError.value(settings.volume, 'volume'));
    }
    _playbackSettings = settings;
    _settingsVersion++;
    _snapshotVersion++;
    return _flushLatest();
  }

  Future<void> _flushLatest() {
    if (_closed || !_configured || _suspended) return Future.value();
    final existing = _draining;
    if (existing != null) return existing;
    final completer = Completer<void>();
    _draining = completer.future;
    scheduleMicrotask(() async {
      try {
        // A subject can deliver its next event between the async drain's return
        // and this continuation. Keep the same completion owner until those
        // arrivals are consumed as well; otherwise a setter can join a worker
        // which has already decided to finish and lose its only wake-up.
        while (!_closed && _configured && !_suspended) {
          final before = _snapshotVersion;
          await _drain();
          if (_snapshotVersion == before) break;
        }
      } finally {
        _draining = null;
        completer.complete();
      }
    });
    return completer.future;
  }

  Future<void> _drain() async {
    final generation = _generation;
    try {
      while (_isCurrent(generation) && _configured && !_suspended) {
        final snapshot = _snapshotVersion;
        final queue = _queue;
        final queueVersion = _queueVersion;
        if (queue != null && queueVersion != _sentQueueVersion) {
          await _invoke(
            generation,
            (delegate) => delegate.setQueue(queue),
            isCurrentRequest: () =>
                identical(_queue, queue) && _acceptsQueue(queue),
          );
          if (!_isCurrent(generation) || _suspended) return;
          _sentQueueVersion = queueVersion;
          if (snapshot != _snapshotVersion) continue;
        }
        final metadata = _metadata;
        final metadataVersion = _metadataVersion;
        if (metadata != null && metadataVersion != _sentMetadataVersion) {
          await _invoke(
            generation,
            (delegate) => delegate.setMediaItem(metadata),
            isCurrentRequest: () =>
                identical(_metadata, metadata) && _acceptsMetadata(metadata),
          );
          if (!_isCurrent(generation) || _suspended) return;
          _sentMetadataVersion = metadataVersion;
          if (snapshot != _snapshotVersion) continue;
        }
        final info = _playbackInfo;
        final infoVersion = _infoVersion;
        if (info != null && infoVersion != _sentInfoVersion) {
          await _invoke(
            generation,
            (delegate) => delegate.setAndroidPlaybackInfo(info),
            isCurrentRequest: () => identical(_playbackInfo, info),
          );
          if (!_isCurrent(generation) || _suspended) return;
          _sentInfoVersion = infoVersion;
          if (snapshot != _snapshotVersion) continue;
        }
        final state = _state;
        final settings = _playbackSettings;
        final settingsVersion = _settingsVersion;
        if (settings != null && settingsVersion != _sentSettingsVersion) {
          await _invoke(generation, (delegate) async {
            if (delegate is SystemMediaSettingsPublisher) {
              await (delegate as SystemMediaSettingsPublisher)
                  .updatePlaybackSettings(settings);
            }
          }, isCurrentRequest: () => identical(_playbackSettings, settings));
          if (!_isCurrent(generation) || _suspended) return;
          _sentSettingsVersion = settingsVersion;
          if (snapshot != _snapshotVersion) continue;
        }
        final stateVersion = _stateVersion;
        if (state != null &&
            _canPublishState &&
            stateVersion != _sentStateVersion) {
          await _invoke(
            generation,
            (delegate) => delegate.setState(state),
            isCurrentRequest: () =>
                identical(_state, state) && _canPublishState,
          );
          if (!_isCurrent(generation) || _suspended) return;
          _sentStateVersion = stateVersion;
          if (snapshot != _snapshotVersion) continue;
        }
        final stopVersion = _stopVersion;
        if (_currentStateIsIdle && stopVersion != _sentStopVersion) {
          await _invoke(
            generation,
            (delegate) => delegate.stopService(const StopServiceRequest()),
            isCurrentRequest: () =>
                _currentStateIsIdle && _stopVersion == stopVersion,
          );
          if (!_isCurrent(generation) || _suspended) return;
          _sentStopVersion = stopVersion;
          if (snapshot != _snapshotVersion) continue;
        }
        if (snapshot != _snapshotVersion) continue;
        _markHealthyIfSynchronized();
        return;
      }
    } catch (error, stack) {
      if (_isCurrent(generation)) _recordFailure(error, stack);
    }
  }

  void _resetPublishedVersions() {
    _sentQueueVersion = -1;
    _sentMetadataVersion = -1;
    _sentStateVersion = -1;
    _sentInfoVersion = -1;
    _sentSettingsVersion = -1;
    // A fresh Linux session is already stopped. Replay an explicit idle state
    // or pending stop, but do not create a blank session just to clear it.
    _sentStopVersion = _currentStateIsIdle && _stopVersion > 0
        ? _stopVersion - 1
        : _stopVersion;
  }

  void _markHealthyIfSynchronized() {
    if (!_recovering ||
        _closed ||
        !_configured ||
        _suspended ||
        _expectsUnobservedSnapshot) {
      return;
    }
    _recovering = false;
    _publishHealth(
      SystemMediaHealth(
        status: platform == SystemMediaPlatform.windows
            ? SystemMediaStatus.unconfirmed
            : SystemMediaStatus.ready,
        message: platform == SystemMediaPlatform.windows
            ? '已向 Windows 发送播放信息，请在系统面板或使用媒体键确认是否可用。'
            : '系统媒体控制已连接',
        canRepublish: true,
      ),
    );
  }

  void _recordFailure(
    Object error,
    StackTrace stack, {
    bool connectionFailure = false,
    bool unknownAsyncError = false,
  }) {
    if (_closed) return;
    _suspended = true;
    _recovering = false;
    _timedOut = _timedOut || error is TimeoutException;
    if (connectionFailure) _configured = false;
    final restartRequired =
        platform != SystemMediaPlatform.linux &&
        (connectionFailure ||
            _timedOut ||
            error is MissingPluginException ||
            (!unknownAsyncError && platform == SystemMediaPlatform.windows));
    if (_health.status == SystemMediaStatus.restartRequired &&
        !restartRequired) {
      return;
    }
    final message = restartRequired
        ? switch (platform) {
            SystemMediaPlatform.android =>
              '系统媒体服务未能启动或连接已中断，本次会话无法安全重新连接。请完全退出后重新打开听泊；若仍无法使用，请更新应用或检查平台配置。',
            SystemMediaPlatform.windows =>
              '系统媒体控制暂不可用，当前版本无法在本次会话中重新建立连接。请完全退出后重新打开；若仍不可用，请更新应用或检查系统支持。',
            _ => '系统媒体控制暂不可用，请完全退出后重新打开应用。',
          }
        : platform == SystemMediaPlatform.linux
        ? '系统媒体控制暂不可用，请确认当前桌面会话可用后重新连接。'
        : '系统媒体信息未能完整同步，可以重发当前播放状态；若仍失败，请完全退出后重新打开应用。';
    _publishHealth(
      SystemMediaHealth(
        status: restartRequired
            ? SystemMediaStatus.restartRequired
            : SystemMediaStatus.degraded,
        message: message,
        canReconnect: platform == SystemMediaPlatform.linux,
        canRepublish: !restartRequired && _configured && !_timedOut,
      ),
    );
  }

  /// Fallback errors include artwork work outside the native platform call.
  /// They indicate degraded publication, not proof that the service died.
  void reportAsyncError(Object error, StackTrace stackTrace) =>
      _recordFailure(error, stackTrace, unknownAsyncError: true);

  void reportInitializationFailure(Object error, StackTrace stackTrace) {
    if (_closed) return;
    _generation++;
    _configured = false;
    _suspended = true;
    _recovering = false;
    _publishHealth(
      const SystemMediaHealth(
        status: SystemMediaStatus.restartRequired,
        message: '系统媒体控制初始化未完成，请完全退出后重新打开听泊；若仍失败，请更新应用或检查平台配置。',
      ),
    );
  }

  void _publishHealth(SystemMediaHealth value) {
    if (_closed || _healthController.isClosed) return;
    _health = value;
    _healthController.add(value);
  }

  @override
  Future<void> reconnect() {
    if (_closed ||
        platform != SystemMediaPlatform.linux ||
        _configuration == null ||
        _health.status == SystemMediaStatus.restartRequired) {
      return Future.value();
    }
    final existing = _reconnecting;
    if (existing != null) return existing;
    final completer = Completer<void>();
    _reconnecting = completer.future;
    unawaited(() async {
      try {
        await _reconnect();
      } finally {
        _reconnecting = null;
        completer.complete();
      }
    }());
    return completer.future;
  }

  Future<void> _reconnect() async {
    _publishHealth(
      const SystemMediaHealth(
        status: SystemMediaStatus.reconnecting,
        message: '正在重新连接系统媒体控制',
      ),
    );
    _configured = false;
    _suspended = true;
    // Revoke old controls and late results before releasing the old bus.
    final generation = ++_generation;
    try {
      final draining = _draining;
      if (draining != null) await draining;
      final old = _delegate;
      if (old != null) await _closeOne(old).timeout(operationTimeout);
      if (_isCurrent(generation)) await _configureNewDelegate();
    } catch (error, stack) {
      if (_isCurrent(generation)) {
        _recordFailure(error, stack, connectionFailure: true);
      }
    }
  }

  @override
  Future<void> republishLatest() {
    if (_closed ||
        !_configured ||
        _timedOut ||
        _health.status == SystemMediaStatus.restartRequired) {
      return Future.value();
    }
    final existing = _republishing;
    if (existing != null) return existing;
    final completer = Completer<void>();
    _republishing = completer.future;
    unawaited(() async {
      try {
        final draining = _draining;
        if (draining != null) await draining;
        if (_closed || !_configured || _timedOut) return;
        _suspended = false;
        _recovering = true;
        _resetPublishedVersions();
        await _flushLatest();
      } finally {
        _republishing = null;
        completer.complete();
      }
    }());
    return completer.future;
  }

  @override
  Future<void> androidForceEnableMediaButtons(
    AndroidForceEnableMediaButtonsRequest request,
  ) => _ancillary(
    (delegate) => delegate.androidForceEnableMediaButtons(request),
  );

  @override
  Future<void> notifyChildrenChanged(NotifyChildrenChangedRequest request) =>
      _ancillary((delegate) => delegate.notifyChildrenChanged(request));

  Future<void> _ancillary(
    Future<void> Function(AudioServicePlatform) action,
  ) async {
    final draining = _draining;
    if (draining != null) await draining;
    if (_closed || !_configured || _suspended) return;
    final generation = _generation;
    try {
      await _invoke(generation, action);
    } catch (error, stack) {
      if (_isCurrent(generation)) _recordFailure(error, stack);
    }
  }

  Future<void> _closeOne(AudioServicePlatform delegate) {
    return _delegateCloses.putIfAbsent(delegate, () {
      final close = closeDelegate;
      return _track(
        Future.sync(() async {
          if (close != null) await close(delegate);
        }),
      );
    });
  }

  /// Completes only after actual pending native operations and release finish.
  /// The app owner may bound its own shutdown wait, but this Future does not
  /// claim that a timed-out platform call was cancelled or resources released.
  Future<void> close() {
    final existing = _closing;
    if (existing != null) return existing;
    final completer = Completer<void>();
    _closing = completer.future;
    _closed = true;
    _configured = false;
    _suspended = true;
    _recovering = false;
    _generation++;
    _callbacks = null;
    _settingsControls = null;
    _metadata = null;
    _queue = null;
    _state = null;
    _playbackSettings = null;
    _health = const SystemMediaHealth(
      status: SystemMediaStatus.closed,
      message: '系统媒体控制已关闭',
    );
    _healthController.add(_health);
    unawaited(
      _close().then<void>(
        (_) => completer.complete(),
        onError: (Object error, StackTrace stack) =>
            completer.completeError(error, stack),
      ),
    );
    return completer.future;
  }

  Future<void> _close() async {
    Object? failure;
    StackTrace? failureStack;
    Object? releaseFailure;
    StackTrace? releaseFailureStack;
    try {
      final draining = _draining;
      if (draining != null) await draining;
      while (_pending.isNotEmpty) {
        await Future.wait(_pending.toList(growable: false));
      }
      final current = _delegate;
      if (current != null) {
        // Even if a prior state timed out, wait for its actual completion before
        // clearing. This prevents a late playing state from reviving the OS UI.
        try {
          await current.setState(
            SetStateRequest(state: PlaybackStateMessage()),
          );
        } catch (error, stack) {
          failure = error;
          failureStack = stack;
        }
        try {
          await current.stopService(const StopServiceRequest());
        } catch (error, stack) {
          failure = error;
          failureStack = stack;
        }
      }
      for (final delegate in _delegates) {
        try {
          await _closeOne(delegate);
        } catch (error, stack) {
          releaseFailure = error;
          releaseFailureStack = stack;
        }
      }
      // A platform-specific close can guarantee release despite an earlier
      // publication error. Without it, surface a failed final clear to the owner.
      if (releaseFailure != null) {
        Error.throwWithStackTrace(releaseFailure, releaseFailureStack!);
      }
      if (failure != null && closeDelegate == null) {
        Error.throwWithStackTrace(failure, failureStack!);
      }
    } finally {
      await _healthController.close();
    }
  }
}

/// Delegates may retain callbacks after their transport is retired. Each view
/// is bound to one generation and cannot command playback after close/reconnect.
final class _GuardedCallbacks
    implements AudioHandlerCallbacks, SystemMediaControlAvailability {
  _GuardedCallbacks(this._current);

  final AudioHandlerCallbacks? Function() _current;
  @override
  bool get systemMediaControlsAvailable => _current() != null;

  Future<void> _run(
    Future<void> Function(AudioHandlerCallbacks callbacks) action,
  ) async {
    final callbacks = _current();
    if (callbacks != null) await action(callbacks);
  }

  @override
  Future<void> prepare(PrepareRequest request) =>
      _run((callbacks) => callbacks.prepare(request));
  @override
  Future<void> prepareFromMediaId(PrepareFromMediaIdRequest request) =>
      _run((callbacks) => callbacks.prepareFromMediaId(request));
  @override
  Future<void> prepareFromSearch(PrepareFromSearchRequest request) =>
      _run((callbacks) => callbacks.prepareFromSearch(request));
  @override
  Future<void> prepareFromUri(PrepareFromUriRequest request) =>
      _run((callbacks) => callbacks.prepareFromUri(request));
  @override
  Future<void> play(PlayRequest request) =>
      _run((callbacks) => callbacks.play(request));
  @override
  Future<void> playFromMediaId(PlayFromMediaIdRequest request) =>
      _run((callbacks) => callbacks.playFromMediaId(request));
  @override
  Future<void> playFromSearch(PlayFromSearchRequest request) =>
      _run((callbacks) => callbacks.playFromSearch(request));
  @override
  Future<void> playFromUri(PlayFromUriRequest request) =>
      _run((callbacks) => callbacks.playFromUri(request));
  @override
  Future<void> playMediaItem(PlayMediaItemRequest request) =>
      _run((callbacks) => callbacks.playMediaItem(request));
  @override
  Future<void> pause(PauseRequest request) =>
      _run((callbacks) => callbacks.pause(request));
  @override
  Future<void> click(ClickRequest request) =>
      _run((callbacks) => callbacks.click(request));
  @override
  Future<void> stop(StopRequest request) =>
      _run((callbacks) => callbacks.stop(request));
  @override
  Future<void> addQueueItem(AddQueueItemRequest request) =>
      _run((callbacks) => callbacks.addQueueItem(request));
  @override
  Future<void> insertQueueItem(InsertQueueItemRequest request) =>
      _run((callbacks) => callbacks.insertQueueItem(request));
  @override
  Future<void> removeQueueItem(RemoveQueueItemRequest request) =>
      _run((callbacks) => callbacks.removeQueueItem(request));
  @override
  Future<void> removeQueueItemAt(RemoveQueueItemAtRequest request) =>
      _run((callbacks) => callbacks.removeQueueItemAt(request));
  @override
  Future<void> skipToNext(SkipToNextRequest request) =>
      _run((callbacks) => callbacks.skipToNext(request));
  @override
  Future<void> skipToPrevious(SkipToPreviousRequest request) =>
      _run((callbacks) => callbacks.skipToPrevious(request));
  @override
  Future<void> fastForward(FastForwardRequest request) =>
      _run((callbacks) => callbacks.fastForward(request));
  @override
  Future<void> rewind(RewindRequest request) =>
      _run((callbacks) => callbacks.rewind(request));
  @override
  Future<void> skipToQueueItem(SkipToQueueItemRequest request) =>
      _run((callbacks) => callbacks.skipToQueueItem(request));
  @override
  Future<void> seek(SeekRequest request) =>
      _run((callbacks) => callbacks.seek(request));
  @override
  Future<void> setRating(SetRatingRequest request) =>
      _run((callbacks) => callbacks.setRating(request));
  @override
  Future<void> setCaptioningEnabled(SetCaptioningEnabledRequest request) =>
      _run((callbacks) => callbacks.setCaptioningEnabled(request));
  @override
  Future<void> setRepeatMode(SetRepeatModeRequest request) =>
      _run((callbacks) => callbacks.setRepeatMode(request));
  @override
  Future<void> setShuffleMode(SetShuffleModeRequest request) =>
      _run((callbacks) => callbacks.setShuffleMode(request));
  @override
  Future<void> seekBackward(SeekBackwardRequest request) =>
      _run((callbacks) => callbacks.seekBackward(request));
  @override
  Future<void> seekForward(SeekForwardRequest request) =>
      _run((callbacks) => callbacks.seekForward(request));
  @override
  Future<void> setSpeed(SetSpeedRequest request) =>
      _run((callbacks) => callbacks.setSpeed(request));
  @override
  Future<dynamic> customAction(CustomActionRequest request) async =>
      _current()?.customAction(request);
  @override
  Future<void> onTaskRemoved(OnTaskRemovedRequest request) =>
      _run((callbacks) => callbacks.onTaskRemoved(request));
  @override
  Future<void> onNotificationDeleted(OnNotificationDeletedRequest request) =>
      _run((callbacks) => callbacks.onNotificationDeleted(request));
  @override
  Future<void> onNotificationClicked(OnNotificationClickedRequest request) =>
      _run((callbacks) => callbacks.onNotificationClicked(request));
  @override
  Future<GetChildrenResponse> getChildren(GetChildrenRequest request) async =>
      await _current()?.getChildren(request) ??
      const GetChildrenResponse(children: []);
  @override
  Future<GetMediaItemResponse> getMediaItem(
    GetMediaItemRequest request,
  ) async =>
      await _current()?.getMediaItem(request) ??
      const GetMediaItemResponse(mediaItem: null);
  @override
  Future<SearchResponse> search(SearchRequest request) async =>
      await _current()?.search(request) ?? const SearchResponse(mediaItems: []);
  @override
  Future<void> androidSetRemoteVolume(AndroidSetRemoteVolumeRequest request) =>
      _run((callbacks) => callbacks.androidSetRemoteVolume(request));
  @override
  Future<void> androidAdjustRemoteVolume(
    AndroidAdjustRemoteVolumeRequest request,
  ) => _run((callbacks) => callbacks.androidAdjustRemoteVolume(request));
}
