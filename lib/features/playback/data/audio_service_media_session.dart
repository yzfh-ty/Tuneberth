import 'dart:async';
import 'dart:io';

import 'package:audio_service/audio_service.dart' as system;
import 'package:audio_service_platform_interface/audio_service_platform_interface.dart';
import 'package:flutter/material.dart' show Color;

import '../../library/domain/music_track.dart';
import '../domain/playback_engine.dart';
import '../domain/system_media_health.dart';
import '../domain/system_media_session.dart';
import 'linux_audio_service_platform.dart';
import 'recoverable_audio_service_platform.dart';

/// Publishes the same queue and state on Android, Windows SMTC and Linux MPRIS.
/// Playback remains owned by the coordinator; this handler owns no player.
final class AudioServiceMediaSession extends system.BaseAudioHandler
    implements
        SystemMediaSession,
        SystemMediaDiagnostics,
        SystemMediaSettingsPublisher {
  AudioServiceMediaSession({this._platform});

  // audio_service owns process-global observers and cannot safely initialize
  // twice, including after a failed first native configure.
  static Future<AudioServiceMediaSession>? _initialization;

  static Future<AudioServiceMediaSession> initialize({
    RecoverableAudioServicePlatform? platform,
  }) => _initialization ??= _initialize(platform);

  static Future<AudioServiceMediaSession> _initialize(
    RecoverableAudioServicePlatform? suppliedPlatform,
  ) async {
    final original = AudioServicePlatform.instance;
    final platform =
        suppliedPlatform ??
        RecoverableAudioServicePlatform(
          platform: Platform.isLinux
              ? SystemMediaPlatform.linux
              : Platform.isAndroid
              ? SystemMediaPlatform.android
              : Platform.isWindows
              ? SystemMediaPlatform.windows
              : SystemMediaPlatform.other,
          delegateFactory: (onError) => Platform.isLinux
              ? LinuxAudioServicePlatform(onError: onError)
              : original,
          closeDelegate: Platform.isLinux
              ? (delegate) async {
                  if (delegate is LinuxAudioServicePlatform) {
                    await delegate.close();
                  }
                }
              : null,
        );
    AudioServicePlatform.instance = platform;
    final handler = AudioServiceMediaSession(platform: platform);
    handler._asyncErrorSubscription = system.AudioService.asyncError.listen(
      (error) => platform.reportAsyncError(error, StackTrace.current),
    );
    try {
      await system.AudioService.init(
        builder: () => handler,
        config: const system.AudioServiceConfig(
          androidNotificationChannelId: 'de.tyverse.tuneberth.playback',
          androidNotificationChannelName: '听泊音乐播放',
          androidNotificationIcon: 'drawable/ic_stat_music',
          notificationColor: Color(0xFF447A72),
          // Retain the foreground service while paused so that a media key can
          // resume playback under Android 12+ background start restrictions.
          androidStopForegroundOnPause: false,
        ),
      );
    } catch (error, stackTrace) {
      // Keep diagnostics visible even when an unexpected plugin initialization
      // error prevents upstream observers from being attached.
      platform.reportInitializationFailure(error, stackTrace);
    }
    return handler;
  }

  final RecoverableAudioServicePlatform? _platform;
  StreamSubscription<Object>? _asyncErrorSubscription;
  SystemMediaControls? _controls;
  bool _disposed = false;
  Future<void>? _closing;
  int _metadataRevision = 0;
  int _queueRevision = 0;
  DateTime? _lastStateTime;
  bool _canGoNext = false;
  bool _canGoPrevious = false;
  int? _queueIndex;
  PlaybackStatus? _lastStatus;
  SystemMediaPlaybackSettings _settings = SystemMediaPlaybackSettings.inactive;
  static const setVolumeAction = 'tuneberth.setVolume';

  @override
  SystemMediaHealth get health =>
      _platform?.health ??
      const SystemMediaHealth(
        status: SystemMediaStatus.unconfirmed,
        message: '系统媒体控制尚未连接。',
      );

  @override
  Stream<SystemMediaHealth> get healthChanges =>
      _platform?.healthChanges ?? const Stream.empty();

  @override
  Future<void> reconnect() async {
    if (!_disposed) await _platform?.reconnect();
  }

  @override
  Future<void> republishLatest() async {
    if (!_disposed) await _platform?.republishLatest();
  }

  @override
  void bindControls(SystemMediaControls controls) {
    if (!_disposed) {
      _controls = controls;
      _platform?.bindPlaybackSettingsControls(controls);
    }
  }

  @override
  Future<void> updatePlaybackSettings(
    SystemMediaPlaybackSettings settings,
  ) async {
    if (_disposed) return;
    if (!settings.volume.isFinite ||
        settings.volume < 0 ||
        settings.volume > 1) {
      throw ArgumentError.value(settings.volume, 'volume');
    }
    _settings = settings;
    await _platform?.updatePlaybackSettings(settings);
  }

  system.AudioServiceRepeatMode get _repeatMode => switch (_settings.loopMode) {
    SystemMediaLoopMode.none => system.AudioServiceRepeatMode.none,
    SystemMediaLoopMode.track => system.AudioServiceRepeatMode.one,
    SystemMediaLoopMode.playlist => system.AudioServiceRepeatMode.all,
  };

  @override
  Future<void> updateMetadata(MusicTrack? track) async {
    if (_disposed) return;
    final revision = ++_metadataRevision;
    _platform?.expectMetadata(track?.id, revision);
    mediaItem.add(
      track == null ? null : _toMediaItem(track, metadataRevision: revision),
    );
    // A track switch must publish its position even if its status is unchanged.
    _lastStatus = null;
  }

  @override
  Future<void> updateQueueMetadata(
    List<MusicTrack> tracks,
    int currentIndex,
  ) async {
    if (_disposed) return;
    _queueIndex = currentIndex >= 0 && currentIndex < tracks.length
        ? currentIndex
        : null;
    final revision = ++_queueRevision;
    _platform?.expectQueue(tracks.map((track) => track.id).toList(), revision);
    queue.add([
      for (final track in tracks) _toMediaItem(track, queueRevision: revision),
    ]);
  }

  @override
  Future<void> updatePlaybackState(
    PlaybackState state, {
    bool canGoNext = false,
    bool canGoPrevious = false,
  }) async {
    if (_disposed) return;
    final item = mediaItem.value;
    if (item != null &&
        state.duration != null &&
        item.duration != state.duration) {
      final revision = ++_metadataRevision;
      _platform?.expectMetadata(item.id, revision);
      mediaItem.add(
        item.copyWith(
          duration: state.duration,
          extras: {
            ...?item.extras,
            RecoverableAudioServicePlatform.metadataRevisionKey: revision,
          },
        ),
      );
    }
    final hasItem = item != null && state.status != PlaybackStatus.idle;
    final nextEnabled = hasItem && canGoNext;
    final previousEnabled = hasItem && canGoPrevious;
    final previous = playbackState.value;
    final controlsChanged =
        _canGoNext != nextEnabled || _canGoPrevious != previousEnabled;
    _canGoNext = nextEnabled;
    _canGoPrevious = previousEnabled;

    // Platforms extrapolate the timeline themselves. Push normal progress at
    // most every five seconds, but publish seeks and status changes immediately.
    if (_lastStatus == state.status &&
        previous.speed == state.playbackRate &&
        previous.repeatMode == _repeatMode &&
        previous.shuffleMode ==
            (_settings.shuffle
                ? system.AudioServiceShuffleMode.all
                : system.AudioServiceShuffleMode.none) &&
        !controlsChanged &&
        previous.queueIndex == (hasItem ? _queueIndex : null) &&
        (previous.position - state.position).abs() <
            const Duration(milliseconds: 500) &&
        DateTime.now().difference(previous.updateTime) <
            const Duration(seconds: 5)) {
      return;
    }
    _lastStatus = state.status;
    final controls = <system.MediaControl>[
      if (previousEnabled) system.MediaControl.skipToPrevious,
      if (hasItem)
        state.status == PlaybackStatus.playing ||
                state.status == PlaybackStatus.loading
            ? system.MediaControl.pause
            : system.MediaControl.play,
      if (nextEnabled) system.MediaControl.skipToNext,
      if (hasItem) system.MediaControl.stop,
    ];
    final updateTime = _nextStateTime();
    _platform?.expectPlaybackState(updateTime);
    playbackState.add(
      system.PlaybackState(
        updateTime: updateTime,
        processingState: switch (state.status) {
          PlaybackStatus.idle => system.AudioProcessingState.idle,
          PlaybackStatus.loading => system.AudioProcessingState.loading,
          PlaybackStatus.playing ||
          PlaybackStatus.paused => system.AudioProcessingState.ready,
          PlaybackStatus.completed => system.AudioProcessingState.completed,
          PlaybackStatus.error => system.AudioProcessingState.error,
        },
        playing:
            hasItem &&
            (state.status == PlaybackStatus.playing ||
                state.status == PlaybackStatus.loading),
        controls: controls,
        androidCompactActionIndices: [
          for (var i = 0; i < controls.length && i < 3; i++) i,
        ],
        systemActions: {
          if (hasItem &&
              (state.status == PlaybackStatus.playing ||
                  state.status == PlaybackStatus.paused ||
                  state.status == PlaybackStatus.completed))
            system.MediaAction.seek,
          if (hasItem && _controls?.setPlaybackRate != null)
            system.MediaAction.setSpeed,
          if (_controls?.setLoopMode != null) system.MediaAction.setRepeatMode,
          if (_controls?.setShuffle != null) system.MediaAction.setShuffleMode,
        },
        repeatMode: _repeatMode,
        shuffleMode: _settings.shuffle
            ? system.AudioServiceShuffleMode.all
            : system.AudioServiceShuffleMode.none,
        speed:
            state.playbackRate.isFinite &&
                state.playbackRate >= PlaybackRates.minimum &&
                state.playbackRate <= PlaybackRates.maximum
            ? state.playbackRate
            : 1,
        updatePosition: state.position,
        queueIndex: hasItem ? _queueIndex : null,
        errorCode: state.status == PlaybackStatus.error ? 1 : null,
        errorMessage: state.errorMessage,
      ),
    );
  }

  DateTime _nextStateTime() {
    final now = DateTime.now();
    final previous = _lastStateTime;
    return _lastStateTime = previous != null && !now.isAfter(previous)
        ? previous.add(const Duration(microseconds: 1))
        : now;
  }

  static system.MediaItem _toMediaItem(
    MusicTrack track, {
    int? metadataRevision,
    int? queueRevision,
  }) {
    return system.MediaItem(
      id: track.id,
      title: track.displayTitle,
      artist: track.displayArtist,
      album: track.displayAlbum,
      duration: track.duration,
      artUri: track.needsRelink
          ? null
          : track.coverPath.trim().isNotEmpty
          ? Uri.file(track.coverPath)
          : track.artwork,
      extras: {
        RecoverableAudioServicePlatform.metadataRevisionKey: ?metadataRevision,
        RecoverableAudioServicePlatform.queueRevisionKey: ?queueRevision,
      },
    );
  }

  @override
  Future<void> play() async => _controls?.play();

  @override
  Future<void> pause() async => _controls?.pause();

  @override
  Future<void> stop() async {
    if (_disposed) return;
    final controls = _controls;
    if (controls != null) {
      await controls.stop();
    } else {
      await super.stop();
    }
  }

  @override
  Future<void> skipToNext() async {
    if (_canGoNext) await _controls?.next();
  }

  @override
  Future<void> skipToPrevious() async {
    if (_canGoPrevious) await _controls?.previous();
  }

  @override
  Future<void> skipToQueueItem(int index) async {
    if (index < 0 || index >= queue.value.length) return;
    await _controls?.skipToQueueItem(index);
  }

  @override
  Future<void> seek(Duration position) async => _controls?.seek(position);

  @override
  Future<void> setSpeed(double speed) async {
    PlaybackRates.validate(speed);
    final setRate = _controls?.setPlaybackRate;
    if (setRate == null) throw UnsupportedError('当前播放引擎不支持倍速');
    await setRate(speed);
  }

  @override
  Future<void> setRepeatMode(system.AudioServiceRepeatMode repeatMode) async {
    if (_disposed) return;
    final setMode = _controls?.setLoopMode;
    if (setMode == null) throw UnsupportedError('当前播放会话不支持循环控制');
    final loop = switch (repeatMode) {
      system.AudioServiceRepeatMode.none => SystemMediaLoopMode.none,
      system.AudioServiceRepeatMode.one => SystemMediaLoopMode.track,
      system.AudioServiceRepeatMode.all => SystemMediaLoopMode.playlist,
      system.AudioServiceRepeatMode.group => throw UnsupportedError(
        '当前播放会话不支持组循环',
      ),
    };
    await setMode(loop);
  }

  @override
  Future<void> setShuffleMode(
    system.AudioServiceShuffleMode shuffleMode,
  ) async {
    if (_disposed) return;
    final setShuffle = _controls?.setShuffle;
    if (setShuffle == null) throw UnsupportedError('当前播放会话不支持随机控制');
    if (shuffleMode == system.AudioServiceShuffleMode.group) {
      throw UnsupportedError('当前播放会话不支持组随机');
    }
    await setShuffle(shuffleMode == system.AudioServiceShuffleMode.all);
  }

  @override
  Future<dynamic> customAction(
    String name, [
    Map<String, dynamic>? extras,
  ]) async {
    if (_disposed) return;
    if (name != setVolumeAction) return super.customAction(name, extras);
    final value = extras?['volume'];
    if (value is! num || !value.isFinite || value < 0 || value > 1) {
      throw ArgumentError.value(value, 'volume');
    }
    final setVolume = _controls?.setVolume;
    if (setVolume == null) throw UnsupportedError('当前播放会话不支持音量控制');
    await setVolume(value.toDouble());
  }

  @override
  Future<void> onNotificationDeleted() => stop();

  @override
  Future<void> dispose() => _closing ??= _dispose();

  Future<void> _dispose() async {
    _disposed = true;
    _controls = null;
    _platform?.expectMetadata(null, ++_metadataRevision);
    _platform?.expectQueue(const [], ++_queueRevision);
    final updateTime = _nextStateTime();
    _platform?.expectPlaybackState(updateTime);
    playbackState.add(system.PlaybackState(updateTime: updateTime));
    mediaItem.add(null);
    queue.add(const []);
    await Future.wait([
      playbackState.close(),
      mediaItem.close(),
      queue.close(),
      queueTitle.close(),
      androidPlaybackInfo.close(),
      ratingStyle.close(),
      customEvent.close(),
      customState.close(),
    ]);
    await _asyncErrorSubscription?.cancel();
    await _platform?.close();
  }
}
