import 'dart:convert';
import 'dart:io';

import 'package:audio_service_mpris/metadata.dart';
import 'package:audio_service_mpris/mpris.dart';
import 'package:audio_service_platform_interface/audio_service_platform_interface.dart';
import 'package:crypto/crypto.dart';
import 'package:dbus/dbus.dart';

import '../domain/system_media_session.dart';

/// Small MPRIS bridge that fixes upstream Stop/relative Seek and owns its bus.
///
/// Register before AudioService.init and close after the audio handler is done.
/// Queue browsing and OpenUri remain unsupported.
final class LinuxAudioServicePlatform extends AudioServicePlatform
    implements SystemMediaSettingsPublisher, SystemMediaSettingsControlHost {
  LinuxAudioServicePlatform({
    DBusClient Function()? clientFactory,
    DateTime Function()? clock,
    this._onError,
  }) : _clientFactory = clientFactory ?? DBusClient.session,
       _clock = clock ?? DateTime.now;

  final DBusClient Function() _clientFactory;
  final DateTime Function() _clock;
  final void Function(Object, StackTrace)? _onError;
  DBusClient? _client;
  LinuxMprisPlayer? _player;
  String? _busName;
  AudioHandlerCallbacks? _callbacks;
  SystemMediaControls? _settingsControls;
  bool _registeredObject = false;
  bool _closed = false;
  bool _closingRequested = false;
  bool _configured = false;
  Future<void>? _configuration;
  Future<void> _updates = Future.value();
  Future<void>? _closing;
  Future<void>? _releasing;

  LinuxMprisPlayer? get player => _player;

  static LinuxAudioServicePlatform registerWith() {
    final platform = LinuxAudioServicePlatform();
    AudioServicePlatform.instance = platform;
    return platform;
  }

  @override
  Future<void> configure(ConfigureRequest request) {
    if (_closed) {
      return Future.error(StateError('Linux media session has been closed'));
    }
    return _configuration ??= _configure(request);
  }

  Future<void> _configure(ConfigureRequest request) async {
    try {
      final client = _clientFactory();
      final player = LinuxMprisPlayer(
        identity: request.config.androidNotificationChannelName,
        clock: _clock,
        callbacks: () => _closed || !_configured ? null : _callbacks,
        settingsControls: () =>
            _closed || !_configured ? null : _settingsControls,
        onError: _reportError,
      );
      _client = client;
      _player = player;
      final name = 'org.mpris.MediaPlayer2.tuneberth.instance$pid';
      await client.registerObject(player);
      _registeredObject = true;
      _checkOpen();
      final reply = await client.requestName(
        name,
        flags: {DBusRequestNameFlag.doNotQueue},
      );
      if (reply != DBusRequestNameReply.primaryOwner &&
          reply != DBusRequestNameReply.alreadyOwner) {
        throw StateError('Cannot acquire MPRIS bus name: $reply');
      }
      _busName = name;
      _checkOpen();
      _configured = true;
    } catch (error, stackTrace) {
      _closed = true;
      _callbacks = null;
      _reportError(error, stackTrace);
      try {
        // Do not call close(): it waits for this configuration attempt.
        await _releaseResources();
      } catch (cleanupError, cleanupStackTrace) {
        _reportError(cleanupError, cleanupStackTrace);
      }
      Error.throwWithStackTrace(error, stackTrace);
    }
  }

  @override
  void setHandlerCallbacks(AudioHandlerCallbacks callbacks) {
    if (!_closed) _callbacks = callbacks;
  }

  @override
  void bindPlaybackSettingsControls(SystemMediaControls controls) {
    if (!_closed) _settingsControls = controls;
  }

  @override
  Future<void> setState(SetStateRequest request) =>
      _update((player) => player.updateState(request.state));

  @override
  Future<void> updatePlaybackSettings(SystemMediaPlaybackSettings settings) =>
      _update((player) => player.updateSettings(settings));

  @override
  Future<void> setMediaItem(SetMediaItemRequest request) =>
      _update((player) => player.updateMediaItem(request.mediaItem));

  // HasTrackList is false; queue remains owned by the application handler.
  @override
  Future<void> setQueue(SetQueueRequest request) async => _checkOpen();

  @override
  Future<void> stopService(StopServiceRequest request) =>
      _update((player) => player.clear());

  @override
  Future<void> notifyChildrenChanged(
    NotifyChildrenChangedRequest request,
  ) async => _checkOpen();

  @override
  Future<void> setAndroidPlaybackInfo(
    SetAndroidPlaybackInfoRequest request,
  ) async => _checkOpen();

  @override
  Future<void> androidForceEnableMediaButtons(
    AndroidForceEnableMediaButtonsRequest request,
  ) async => _checkOpen();

  void _checkOpen() {
    if (_closed) throw StateError('Linux media session has been closed');
  }

  Future<void> _update(Future<void> Function(LinuxMprisPlayer player) action) {
    if (_closed) {
      return Future.error(StateError('Linux media session has been closed'));
    }
    final update = _updates.then((_) async {
      final configuration = _configuration;
      if (configuration == null) {
        throw StateError('Linux media session has not been configured');
      }
      await configuration;
      _checkOpen();
      final player = _player;
      if (!_configured || player == null) {
        throw StateError('Linux media session is not available');
      }
      await action(player);
    });
    // A failed publication is returned to its caller, but must not poison
    // later snapshots or create an unobserved error on the operation tail.
    _updates = update.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return update;
  }

  void _reportError(Object error, StackTrace stackTrace) {
    if (_closingRequested) return;
    try {
      _onError?.call(error, stackTrace);
    } catch (_) {
      // A health observer must not turn a contained D-Bus error into an
      // unhandled asynchronous exception.
    }
  }

  Future<void> close() => _closing ??= _close();

  Future<void> _close() async {
    _closed = true;
    _closingRequested = true;
    _callbacks = null;
    _settingsControls = null;
    _player?.retire();
    // DBusClient cannot cancel an in-flight connect. Retain ownership until
    // it settles; a late registration/name acquisition must still be released.
    try {
      await _configuration;
    } catch (_) {
      // Configuration reports its own failure and attempts cleanup once.
    }
    await _updates;
    await _releaseResources();
  }

  Future<void> _releaseResources() => _releasing ??= _release();

  Future<void> _release() async {
    final client = _client;
    final player = _player;
    final name = _busName;
    _client = null;
    _player = null;
    _busName = null;
    _configured = false;
    player?.retire();
    await player?.drainSignals();
    if (client == null) return;
    Object? failure;
    StackTrace? failureStackTrace;
    void failed(Object error, StackTrace stackTrace) {
      failure ??= error;
      failureStackTrace ??= stackTrace;
    }

    try {
      // registerObject attaches its client/tree before awaiting connect, so a
      // thrown registration may still require unregistering the object.
      if (player != null &&
          (_registeredObject || identical(player.client, client))) {
        await client.unregisterObject(player);
      }
    } catch (error, stackTrace) {
      failed(error, stackTrace);
    } finally {
      player?.client = null;
      _registeredObject = false;
    }
    try {
      if (name != null) await client.releaseName(name);
    } catch (error, stackTrace) {
      failed(error, stackTrace);
    }
    try {
      await client.close();
    } catch (error, stackTrace) {
      failed(error, stackTrace);
    }
    if (failure != null) {
      Error.throwWithStackTrace(failure!, failureStackTrace!);
    }
  }
}

/// Reuses the package's D-Bus dispatch/introspection while providing working
/// control methods. No listeners attach to upstream's private stream objects.
final class LinuxMprisPlayer extends OrgMprisMediaPlayer2 {
  LinuxMprisPlayer({
    required super.identity,
    required this._clock,
    required this._callbacks,
    SystemMediaControls? Function()? settingsControls,
    this._onError,
  }) : _settingsControls = settingsControls ?? (() => null),
       super(path: DBusObjectPath('/org/mpris/MediaPlayer2'));

  final DateTime Function() _clock;
  final AudioHandlerCallbacks? Function() _callbacks;
  final SystemMediaControls? Function() _settingsControls;
  AudioHandlerCallbacks? get _activeCallbacks {
    final callbacks = _retired ? null : _callbacks();
    if (callbacks is SystemMediaControlAvailability &&
        !(callbacks as SystemMediaControlAvailability)
            .systemMediaControlsAvailable) {
      return null;
    }
    return callbacks;
  }

  final void Function(Object, StackTrace)? _onError;
  Future<void> _signals = Future.value();
  List<_SignalPublication>? _publicationBatch;
  bool _retired = false;
  Set<MediaActionMessage> _actions = {};
  bool _playing = false;
  bool _advancing = false;
  bool _seekReady = false;
  double _speed = 1;
  DateTime? _updateTime;
  Duration _updatePosition = Duration.zero;
  Duration? _duration;
  String? _trackPath;
  SystemMediaPlaybackSettings _settings = SystemMediaPlaybackSettings.inactive;

  String? get trackPath => _trackPath;

  /// Upstream property setters discard emitPropertiesChanged's Future. Catch
  /// at the shared signal boundary so those paths cannot leak async errors.
  /// Explicit updates separately await and rethrow their own batch's failure.
  @override
  Future<void> emitSignal(
    String interface,
    String name, [
    Iterable<DBusValue> values = const [],
  ]) {
    if (_retired) return Future.value();
    final publication = _SignalPublication();
    _publicationBatch?.add(publication);
    final owner = client;
    final snapshot = List<DBusValue>.unmodifiable(values);
    final send = _signals.then((_) async {
      if (_retired) return;
      if (owner == null || !identical(client, owner)) {
        throw StateError('Linux media signal has no active bus');
      }
      await owner.emitSignal(
        path: path,
        interface: interface,
        name: name,
        values: snapshot,
      );
    });
    publication.completion = send.then<void>(
      (_) {},
      onError: (Object error, StackTrace stackTrace) {
        publication.error = error;
        publication.stackTrace = stackTrace;
        try {
          _onError?.call(error, stackTrace);
        } catch (_) {
          // Health callbacks are advisory and may not break signal draining.
        }
      },
    );
    return _signals = publication.completion;
  }

  Future<void> _publish(void Function() update) async {
    if (_retired) throw StateError('Linux media player has been retired');
    final batch = <_SignalPublication>[];
    final previous = _publicationBatch;
    _publicationBatch = batch;
    try {
      update();
    } finally {
      _publicationBatch = previous;
    }
    for (final publication in batch) {
      await publication.completion;
    }
    for (final publication in batch) {
      final error = publication.error;
      if (error != null) {
        Error.throwWithStackTrace(error, publication.stackTrace!);
      }
    }
  }

  void retire() {
    _retired = true;
    _actions = {};
    _seekReady = false;
  }

  Future<void> drainSignals() => _signals;

  Duration get currentPosition {
    var value = _updatePosition;
    final time = _updateTime;
    if (_advancing && time != null) {
      final elapsed = _clock().difference(time).inMicroseconds;
      if (elapsed > 0) {
        value += Duration(microseconds: (elapsed * _speed).round());
      }
    }
    return _clamp(value);
  }

  Duration _clamp(Duration value) {
    if (value < Duration.zero) return Duration.zero;
    final duration = _duration;
    if (duration != null && value > duration) return duration;
    return value;
  }

  Future<void> updateState(PlaybackStateMessage state) => _publish(() {
    _updatePosition = state.updatePosition;
    _updateTime = state.updateTime;
    _speed = state.speed.isFinite && state.speed >= 0.5 && state.speed <= 2
        ? state.speed
        : 1;
    _playing = state.playing;
    _advancing =
        state.playing &&
        state.processingState == AudioProcessingStateMessage.ready;
    _seekReady =
        state.processingState == AudioProcessingStateMessage.ready ||
        state.processingState == AudioProcessingStateMessage.completed;
    final stopped =
        state.processingState == AudioProcessingStateMessage.idle ||
        state.processingState == AudioProcessingStateMessage.completed ||
        state.processingState == AudioProcessingStateMessage.error;
    playbackState = stopped ? 'Stopped' : (_playing ? 'Playing' : 'Paused');
    _actions = {
      ...state.controls.map((control) => control.action),
      ...state.systemActions,
    };
    _emitCapabilities();
  });

  Future<void> updateSettings(SystemMediaPlaybackSettings settings) {
    if (!settings.volume.isFinite ||
        settings.volume < 0 ||
        settings.volume > 1) {
      return Future.error(ArgumentError.value(settings.volume, 'volume'));
    }
    return _publish(() {
      _settings = settings;
      emitPropertiesChanged(
        'org.mpris.MediaPlayer2.Player',
        changedProperties: {
          'Volume': getVolume(),
          'LoopStatus': getLoopStatus(),
          'Shuffle': getShuffle(),
        },
      );
    });
  }

  Future<void> updateMediaItem(MediaItemMessage item) => _publish(() {
    final path =
        '/org/mpris/MediaPlayer2/track/t${sha256.convert(utf8.encode(item.id))}';
    if (path != _trackPath) {
      _updatePosition = Duration.zero;
      _updateTime = _clock();
      // New metadata arrives before source load finishes. None of the old
      // track's controls or readiness can authorize a seek into the new one.
      _actions = {};
      _seekReady = false;
      _advancing = false;
    }
    _trackPath = path;
    _duration = item.duration;
    metadata = _TrackMetadata(item, path);
    _emitCapabilities();
  });

  Future<void> clear() => _publish(() {
    _playing = false;
    _advancing = false;
    _actions = {};
    _seekReady = false;
    _updatePosition = Duration.zero;
    _updateTime = null;
    _duration = null;
    _trackPath = null;
    playbackState = 'Stopped';
    metadata = Metadata(title: '');
    _emitCapabilities();
  });

  bool _has(MediaActionMessage action) =>
      !_retired &&
      _activeCallbacks != null &&
      _trackPath != null &&
      _actions.contains(action);

  void _emitCapabilities() {
    emitPropertiesChanged(
      'org.mpris.MediaPlayer2.Player',
      changedProperties: {
        'CanGoNext': getCanGoNext(),
        'CanGoPrevious': getCanGoPrevious(),
        'CanPlay': getCanPlay(),
        'CanPause': getCanPause(),
        'CanSeek': getCanSeek(),
        'CanControl': getCanControl(),
        'Rate': getRate(),
        'MinimumRate': getMinimumRate(),
        'MaximumRate': getMaximumRate(),
      },
    );
  }

  @override
  DBusInt64 getPosition() => DBusInt64(currentPosition.inMicroseconds);

  @override
  DBusDouble getRate() => DBusDouble(_speed);

  @override
  DBusDouble getVolume() => DBusDouble(_settings.volume);

  @override
  DBusString getLoopStatus() => DBusString(switch (_settings.loopMode) {
    SystemMediaLoopMode.none => 'None',
    SystemMediaLoopMode.track => 'Track',
    SystemMediaLoopMode.playlist => 'Playlist',
  });

  DBusBoolean getShuffle() => DBusBoolean(_settings.shuffle);

  @override
  List<DBusIntrospectInterface> introspect() => [
    for (final interface in super.introspect())
      if (interface.name == 'org.mpris.MediaPlayer2.Player')
        DBusIntrospectInterface(
          interface.name,
          methods: interface.methods,
          signals: interface.signals,
          annotations: interface.annotations,
          properties: [
            ...interface.properties,
            DBusIntrospectProperty(
              'Shuffle',
              DBusSignature('b'),
              access: DBusPropertyAccess.readwrite,
            ),
          ],
        )
      else
        interface,
  ];

  @override
  Future<DBusMethodResponse> handleMethodCall(DBusMethodCall methodCall) async {
    if (methodCall.interface == 'org.mpris.MediaPlayer2.Player' &&
        methodCall.name == 'SetPosition') {
      if (methodCall.signature != DBusSignature('ox')) {
        return DBusMethodErrorResponse.invalidArgs();
      }
      // DBusObjectPath.toString() is a diagnostic wrapper, not the wire path.
      // Upstream passes that wrapper and silently fails the current-track test.
      try {
        return await doSetPosition(
          methodCall.values[0].asObjectPath().value,
          methodCall.values[1].asInt64(),
        );
      } catch (_) {
        return DBusMethodErrorResponse.failed();
      }
    }
    return super.handleMethodCall(methodCall);
  }

  @override
  Future<DBusMethodResponse> getProperty(String interface, String name) async {
    if (interface == 'org.mpris.MediaPlayer2.Player' && name == 'Shuffle') {
      return DBusMethodSuccessResponse([DBusVariant(getShuffle())]);
    }
    return super.getProperty(interface, name);
  }

  @override
  Future<DBusMethodResponse> setProperty(
    String interface,
    String name,
    DBusValue value,
  ) async {
    if (interface == 'org.mpris.MediaPlayer2.Player' && name == 'Shuffle') {
      if (value.signature != DBusSignature('b')) {
        return DBusMethodErrorResponse.invalidArgs();
      }
      return setShuffle(value.asBoolean());
    }
    return super.setProperty(interface, name, value);
  }

  @override
  Future<DBusMethodResponse> getAllProperties(String interface) async {
    final response = await super.getAllProperties(interface);
    if (interface != 'org.mpris.MediaPlayer2.Player' ||
        response is! DBusMethodSuccessResponse) {
      return response;
    }
    return DBusMethodSuccessResponse([
      DBusDict.stringVariant({
        ...response.values.single.asStringVariantDict(),
        'Shuffle': getShuffle(),
      }),
    ]);
  }

  @override
  DBusDouble getMinimumRate() => DBusDouble(
    _has(MediaActionMessage.setSpeed) ? 0.5 : (_speed < 1 ? _speed : 1),
  );

  @override
  DBusDouble getMaximumRate() => DBusDouble(
    _has(MediaActionMessage.setSpeed) ? 2 : (_speed > 1 ? _speed : 1),
  );

  @override
  DBusBoolean getCanGoNext() =>
      DBusBoolean(_has(MediaActionMessage.skipToNext));

  @override
  DBusBoolean getCanGoPrevious() =>
      DBusBoolean(_has(MediaActionMessage.skipToPrevious));

  @override
  DBusBoolean getCanPlay() => DBusBoolean(
    _has(MediaActionMessage.play) || _has(MediaActionMessage.playPause),
  );

  @override
  DBusBoolean getCanPause() => DBusBoolean(
    _has(MediaActionMessage.pause) || _has(MediaActionMessage.playPause),
  );

  @override
  DBusBoolean getCanSeek() =>
      DBusBoolean(_seekReady && _has(MediaActionMessage.seek));

  @override
  DBusBoolean getCanControl() => DBusBoolean(_activeCallbacks != null);

  Future<DBusMethodResponse> _control(
    Future<void> Function(AudioHandlerCallbacks callbacks) action,
  ) async {
    final callbacks = _activeCallbacks;
    if (callbacks != null) await action(callbacks);
    return DBusMethodSuccessResponse();
  }

  @override
  Future<DBusMethodResponse> doStop() =>
      _control((callbacks) => callbacks.stop(const StopRequest()));

  @override
  Future<DBusMethodResponse> doPlay() => getCanPlay().value
      ? _control((callbacks) => callbacks.play(const PlayRequest()))
      : Future.value(DBusMethodSuccessResponse());

  @override
  Future<DBusMethodResponse> doPause() => getCanPause().value
      ? _control((callbacks) => callbacks.pause(const PauseRequest()))
      : Future.value(DBusMethodSuccessResponse());

  @override
  Future<DBusMethodResponse> doPlayPause() => _playing ? doPause() : doPlay();

  @override
  Future<DBusMethodResponse> doNext() => getCanGoNext().value
      ? _control((callbacks) => callbacks.skipToNext(const SkipToNextRequest()))
      : Future.value(DBusMethodSuccessResponse());

  @override
  Future<DBusMethodResponse> doPrevious() => getCanGoPrevious().value
      ? _control(
          (callbacks) =>
              callbacks.skipToPrevious(const SkipToPreviousRequest()),
        )
      : Future.value(DBusMethodSuccessResponse());

  Future<DBusMethodResponse> _seek(Duration target) async {
    if (!getCanSeek().value) return DBusMethodSuccessResponse();
    final clamped = _clamp(target);
    final track = _trackPath;
    await _activeCallbacks!.seek(SeekRequest(position: clamped));
    if (_retired || track != _trackPath) return DBusMethodSuccessResponse();
    _updatePosition = clamped;
    _updateTime = _clock();
    try {
      await _publish(() => emitSeeked(clamped));
    } catch (_) {
      return DBusMethodErrorResponse.failed();
    }
    return DBusMethodSuccessResponse();
  }

  @override
  Future<DBusMethodResponse> doSeek(int offset) =>
      _seek(currentPosition + Duration(microseconds: offset));

  @override
  Future<DBusMethodResponse> doSetPosition(String trackId, int position) async {
    if (trackId != _trackPath || position < 0) {
      return DBusMethodSuccessResponse();
    }
    final target = Duration(microseconds: position);
    if (_duration != null && target > _duration!) {
      return DBusMethodSuccessResponse();
    }
    return _seek(target);
  }

  @override
  Future<DBusMethodResponse> doOpenUri(String uri) async =>
      DBusMethodErrorResponse.notSupported();

  @override
  Future<DBusMethodResponse> setVolume(double value) async {
    if (!value.isFinite) {
      return DBusMethodErrorResponse.invalidArgs();
    }
    final controls = _retired ? null : _settingsControls();
    final setVolume = controls?.setVolume;
    if (_activeCallbacks == null ||
        setVolume == null ||
        !_settings.canSetVolume) {
      return DBusMethodErrorResponse.notSupported();
    }
    try {
      await setVolume(value.clamp(0.0, 1.0));
      return DBusMethodSuccessResponse();
    } catch (_) {
      return DBusMethodErrorResponse.failed();
    }
  }

  @override
  Future<DBusMethodResponse> setLoopStatus(String value) async {
    final repeat = switch (value) {
      'None' => AudioServiceRepeatModeMessage.none,
      'Track' => AudioServiceRepeatModeMessage.one,
      'Playlist' => AudioServiceRepeatModeMessage.all,
      _ => null,
    };
    if (repeat == null) return DBusMethodErrorResponse.invalidArgs();
    final setMode = _retired ? null : _settingsControls()?.setLoopMode;
    if (_activeCallbacks == null ||
        setMode == null ||
        !_settings.canSetLoopMode) {
      return DBusMethodErrorResponse.notSupported();
    }
    try {
      await setMode(switch (repeat) {
        AudioServiceRepeatModeMessage.none => SystemMediaLoopMode.none,
        AudioServiceRepeatModeMessage.one => SystemMediaLoopMode.track,
        _ => SystemMediaLoopMode.playlist,
      });
      return DBusMethodSuccessResponse();
    } catch (_) {
      return DBusMethodErrorResponse.failed();
    }
  }

  Future<DBusMethodResponse> setShuffle(bool value) async {
    final setShuffle = _retired ? null : _settingsControls()?.setShuffle;
    if (_activeCallbacks == null ||
        setShuffle == null ||
        !_settings.canSetShuffle) {
      return DBusMethodErrorResponse.notSupported();
    }
    try {
      await setShuffle(value);
      return DBusMethodSuccessResponse();
    } catch (_) {
      return DBusMethodErrorResponse.failed();
    }
  }

  @override
  Future<DBusMethodResponse> setRate(double value) async {
    if (!value.isFinite || value < 0.5 || value > 2) {
      return DBusMethodErrorResponse.invalidArgs();
    }
    if (value == _speed) return DBusMethodSuccessResponse();
    if (!_has(MediaActionMessage.setSpeed)) {
      return DBusMethodErrorResponse.notSupported();
    }
    // The callback publishes its confirmed speed; do not optimistically move
    // the MPRIS timeline ahead of a rejected/failed native mutation.
    try {
      return await _control(
        (callbacks) => callbacks.setSpeed(SetSpeedRequest(speed: value)),
      );
    } catch (_) {
      // D-Bus dispatch expects a response, including native/storage failures.
      return DBusMethodErrorResponse.failed();
    }
  }
}

final class _SignalPublication {
  late final Future<void> completion;
  Object? error;
  StackTrace? stackTrace;
}

final class _TrackMetadata extends Metadata {
  _TrackMetadata(MediaItemMessage item, this.trackPath)
    : super(
        title: item.title,
        length: item.duration,
        artist: item.artist == null ? null : [item.artist!],
        album: item.album,
        genre: item.genre == null ? null : [item.genre!],
        artUrl: item.artUri?.toString(),
      );

  final String trackPath;

  @override
  DBusValue toValue() => DBusDict.stringVariant({
    ...super.toValue().asStringVariantDict(),
    'mpris:trackid': DBusObjectPath(trackPath),
  });
}
