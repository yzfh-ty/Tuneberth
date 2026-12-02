import 'dart:async';

import 'package:media_kit/media_kit.dart';

import '../domain/playback_engine.dart';
import '../domain/playback_source.dart';

/// Cross-platform audio [PlaybackEngine] powered by `media_kit` / libmpv.
///
/// Forwards [PlaybackSource.headers] (such as 115's bound `User-Agent`) to the
/// underlying media stream and supports HTTP Range seeking and audio output
/// device selection on desktop platforms.
class MediaKitPlaybackEngine implements PlaybackEngine {
  MediaKitPlaybackEngine({Player? player})
    : _player = player ?? _createPlayer() {
    _subscriptions = [
      _player.stream.playing.listen((playing) {
        if (_disposed || _currentTrackId == null) return;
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
        if (_disposed || _currentTrackId == null) return;
        if (buffering && _lastState.status != PlaybackStatus.playing) {
          _emit(_lastState.copyWith(status: PlaybackStatus.loading));
        }
      }),
      _player.stream.position.listen((position) {
        if (_disposed || _currentTrackId == null) return;
        _emit(_lastState.copyWith(position: position));
      }),
      _player.stream.duration.listen((duration) {
        if (_disposed || _currentTrackId == null) return;
        if (duration > Duration.zero) {
          _emit(_lastState.copyWith(duration: duration));
        }
      }),
      _player.stream.completed.listen((completed) {
        if (_disposed || !completed || _currentTrackId == null) return;
        _emit(_lastState.copyWith(status: PlaybackStatus.completed));
      }),
      _player.stream.error.listen((message) {
        if (_disposed || _currentTrackId == null || message.trim().isEmpty) {
          return;
        }
        _emit(
          _lastState.copyWith(
            status: PlaybackStatus.error,
            errorMessage: message.trim(),
          ),
        );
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
  final _controller = StreamController<PlaybackState>.broadcast();
  late final List<StreamSubscription<Object?>> _subscriptions;

  String? _currentTrackId;
  double _volume = 0.7;
  bool _muted = false;
  bool _disposed = false;
  PlaybackState _lastState = const PlaybackState(status: PlaybackStatus.idle);

  @override
  Stream<PlaybackState> get states => _controller.stream;

  @override
  Future<void> load(
    PlaybackSource source, {
    Duration position = Duration.zero,
  }) async {
    if (_disposed) return;
    _currentTrackId = source.trackId;
    _emit(
      PlaybackState(
        status: PlaybackStatus.loading,
        trackId: source.trackId,
        position: position,
      ),
    );

    final resource = source.uri.isScheme('file')
        ? source.uri.toFilePath()
        : source.uri.toString();
    final media = Media(
      resource,
      httpHeaders: source.headers.isEmpty ? null : source.headers,
      start: position > Duration.zero ? position : null,
    );

    await _player.open(media, play: false);
    await _applyVolume();
  }

  @override
  Future<void> play() async {
    if (_disposed) return;
    await _player.play();
  }

  @override
  Future<void> pause() async {
    if (_disposed) return;
    await _player.pause();
  }

  @override
  Future<void> seek(Duration position) async {
    if (_disposed) return;
    final clamped = position < Duration.zero ? Duration.zero : position;
    await _player.seek(clamped);
    if (_currentTrackId != null) {
      _emit(_lastState.copyWith(position: clamped));
    }
  }

  @override
  Future<void> stop() async {
    if (_disposed) return;
    _currentTrackId = null;
    await _player.stop();
    _emit(const PlaybackState(status: PlaybackStatus.idle));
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

  Future<void> _applyVolume() {
    final target = _muted ? 0.0 : _volume * 100.0;
    return _player.setVolume(target);
  }

  @override
  Future<List<AudioOutputDeviceInfo>> listAudioDevices() async {
    if (_disposed) return const [];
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

  @override
  Future<void> setAudioDevice(String deviceId) async {
    if (_disposed) return;
    final targetId = deviceId.trim().isEmpty ? 'auto' : deviceId.trim();
    final matched = _player.state.audioDevices
        .where((d) => d.name == targetId)
        .firstOrNull;
    if (matched != null) {
      await _player.setAudioDevice(matched);
    } else if (targetId == 'auto') {
      await _player.setAudioDevice(AudioDevice.auto());
    }
  }

  void _emit(PlaybackState state) {
    _lastState = state;
    if (!_controller.isClosed) {
      _controller.add(state);
    }
  }

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    for (final sub in _subscriptions) {
      await sub.cancel();
    }
    await _player.dispose();
    await _controller.close();
  }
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
