import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';

import '../../../core/network/open115_gateway.dart';
import '../../../core/storage/app_preferences.dart';
import '../../library/data/tuneberth_library_repository.dart';
import '../../library/domain/lyrics_parser.dart';
import '../../library/domain/music_track.dart';
import '../domain/playback_engine.dart';
import '../domain/playback_source.dart';
import '../domain/system_media_session.dart';

enum PlaybackMode {
  sequence('顺序播放'),
  repeatAll('列表循环'),
  repeatOne('单曲循环'),
  shuffle('随机播放');

  const PlaybackMode(this.label);
  final String label;

  static PlaybackMode fromName(String raw) {
    return PlaybackMode.values.firstWhere(
      (mode) => mode.name == raw,
      orElse: () => PlaybackMode.repeatAll,
    );
  }
}

/// Central playback coordinator owning the queue, request generation guard,
/// short-lived 115 URL recovery, lyrics sync, and history persistence.
class PlaybackCoordinator extends ChangeNotifier {
  PlaybackCoordinator({
    required this._engine,
    required this._cloudGateway,
    this._repository,
    this._preferences,
    this._mediaSession = const NoopSystemMediaSession(),
    Random? random,
  }) : _random = random ?? Random() {
    _volume = _preferences?.volume ?? 0.7;
    _muted = _preferences?.muted ?? false;
    _mode = PlaybackMode.fromName(_preferences?.playbackMode ?? 'repeatAll');
    _selectedAudioDevice = _preferences?.audioOutputDevice ?? '';
    _engineSub = _engine.states.listen(_handleEngineState);
    unawaited(_applyInitialEngineConfig());
  }

  final PlaybackEngine _engine;
  final Open115Gateway _cloudGateway;
  final TuneberthLibraryRepository? _repository;
  final AppPreferences? _preferences;
  final SystemMediaSession _mediaSession;
  final Random _random;

  StreamSubscription<PlaybackState>? _engineSub;

  List<MusicTrack> _queue = const [];
  int _queueIndex = -1;
  PlaybackState _state = const PlaybackState(status: PlaybackStatus.idle);
  PlaybackMode _mode = PlaybackMode.repeatAll;
  double _volume = 0.7;
  bool _muted = false;
  List<AudioOutputDeviceInfo> _audioDevices = const [];
  String _selectedAudioDevice = '';

  ParsedLyrics _lyrics = ParsedLyrics.empty;
  int _activeLyricIndex = -1;

  int _requestGeneration = 0;
  bool _recoveredCurrentTrack = false;
  bool _wantPlaying = false;
  DateTime _lastHistorySave = DateTime.fromMillisecondsSinceEpoch(0);
  bool _disposed = false;

  List<MusicTrack> get queue => List<MusicTrack>.unmodifiable(_queue);
  int get queueIndex => _queueIndex;
  MusicTrack? get currentTrack =>
      (_queueIndex >= 0 && _queueIndex < _queue.length)
      ? _queue[_queueIndex]
      : null;

  PlaybackState get state => _state;
  PlaybackStatus get status => _state.status;
  bool get isPlaying => _state.status == PlaybackStatus.playing;
  bool get isLoading => _state.status == PlaybackStatus.loading;
  bool get hasTrack => currentTrack != null;
  Duration get position => _state.position;
  Duration get duration =>
      _state.duration ?? currentTrack?.duration ?? Duration.zero;
  String? get errorMessage => _state.errorMessage;

  PlaybackMode get mode => _mode;
  double get volume => _volume;
  bool get muted => _muted;
  List<AudioOutputDeviceInfo> get audioDevices =>
      List<AudioOutputDeviceInfo>.unmodifiable(_audioDevices);
  String get selectedAudioDevice => _selectedAudioDevice;

  ParsedLyrics get lyrics => _lyrics;
  int get activeLyricIndex => _activeLyricIndex;

  bool get canGoPrevious =>
      _queue.isNotEmpty &&
      (_queueIndex > 0 ||
          _mode == PlaybackMode.repeatAll ||
          _mode == PlaybackMode.shuffle ||
          position.inSeconds > 3);

  bool get canGoNext =>
      _queue.isNotEmpty &&
      (_queueIndex < _queue.length - 1 ||
          _mode == PlaybackMode.repeatAll ||
          _mode == PlaybackMode.shuffle);

  Future<void> _applyInitialEngineConfig() async {
    await _engine.setVolume(_volume);
    await _engine.setMuted(_muted);
    if (_selectedAudioDevice.isNotEmpty) {
      await _engine.setAudioDevice(_selectedAudioDevice);
    }
    await refreshAudioDevices();
  }

  Future<void> refreshAudioDevices() async {
    try {
      final devices = await _engine.listAudioDevices();
      if (_disposed) return;
      _audioDevices = devices;
      notifyListeners();
    } catch (_) {
      // Ignore device listing failures on platforms without device selection.
    }
  }

  /// Replaces the playback queue and begins playing [startIndex].
  Future<void> playQueue(
    List<MusicTrack> tracks, {
    int startIndex = 0,
    bool resumeLastPosition = false,
  }) async {
    if (tracks.isEmpty) return;
    _queue = List<MusicTrack>.from(tracks);
    final safeIndex = startIndex.clamp(0, _queue.length - 1);
    await _playIndex(safeIndex, resumeLastPosition: resumeLastPosition);
  }

  /// Plays [track], optionally within [contextQueue].
  Future<void> playTrack(
    MusicTrack track, {
    List<MusicTrack>? contextQueue,
  }) async {
    final sourceQueue = (contextQueue != null && contextQueue.isNotEmpty)
        ? List<MusicTrack>.from(contextQueue)
        : [track];
    var index = sourceQueue.indexWhere((t) => t.id == track.id);
    if (index < 0) {
      sourceQueue.insert(0, track);
      index = 0;
    }
    await playQueue(sourceQueue, startIndex: index);
  }

  Future<void> playQueueIndex(int index) async {
    if (index < 0 || index >= _queue.length) return;
    await _playIndex(index);
  }

  void addToQueue(MusicTrack track) {
    if (_queue.any((t) => t.id == track.id)) return;
    _queue = [..._queue, track];
    notifyListeners();
  }

  Future<void> removeFromQueue(int index) async {
    if (index < 0 || index >= _queue.length) return;
    final removingCurrent = index == _queueIndex;
    final updated = List<MusicTrack>.from(_queue)..removeAt(index);
    _queue = updated;

    if (updated.isEmpty) {
      _queueIndex = -1;
      await stop();
      return;
    }

    if (removingCurrent) {
      final nextIndex = index.clamp(0, updated.length - 1);
      await _playIndex(nextIndex);
    } else if (index < _queueIndex) {
      _queueIndex--;
      notifyListeners();
    } else {
      notifyListeners();
    }
  }

  Future<void> clearQueue() async {
    _queue = const [];
    _queueIndex = -1;
    await stop();
  }

  Future<void> togglePlayPause() async {
    final track = currentTrack;
    if (track == null) return;
    if (_state.status == PlaybackStatus.playing) {
      _wantPlaying = false;
      await _engine.pause();
    } else if (_state.status == PlaybackStatus.error ||
        _state.status == PlaybackStatus.idle ||
        _state.status == PlaybackStatus.completed) {
      await _playIndex(_queueIndex, forceRefreshCloudUrl: true);
    } else {
      _wantPlaying = true;
      await _engine.play();
    }
  }

  Future<void> pause() async {
    _wantPlaying = false;
    await _engine.pause();
  }

  Future<void> seek(Duration position) async {
    if (currentTrack == null) return;
    final maxDuration = duration;
    var target = position;
    if (target < Duration.zero) target = Duration.zero;
    if (maxDuration > Duration.zero && target > maxDuration) {
      target = maxDuration;
    }
    await _engine.seek(target);
    _updateActiveLyric(target);
  }

  Future<void> next({bool autoAdvance = false}) async {
    if (_queue.isEmpty) return;

    if (autoAdvance && _mode == PlaybackMode.repeatOne) {
      await _playIndex(_queueIndex);
      return;
    }

    if (_mode == PlaybackMode.shuffle) {
      if (_queue.length == 1) {
        await _playIndex(0);
        return;
      }
      var nextIdx = _random.nextInt(_queue.length);
      if (nextIdx == _queueIndex) {
        nextIdx = (_queueIndex + 1) % _queue.length;
      }
      await _playIndex(nextIdx);
      return;
    }

    if (_queueIndex < _queue.length - 1) {
      await _playIndex(_queueIndex + 1);
      return;
    }

    if (_mode == PlaybackMode.repeatAll || !autoAdvance) {
      await _playIndex(0);
    } else {
      _wantPlaying = false;
      notifyListeners();
    }
  }

  Future<void> previous() async {
    if (_queue.isEmpty) return;
    if (position.inSeconds > 3) {
      await seek(Duration.zero);
      return;
    }
    if (_mode == PlaybackMode.shuffle && _queue.length > 1) {
      var prevIdx = _random.nextInt(_queue.length);
      if (prevIdx == _queueIndex) {
        prevIdx = (_queueIndex - 1 + _queue.length) % _queue.length;
      }
      await _playIndex(prevIdx);
      return;
    }
    if (_queueIndex > 0) {
      await _playIndex(_queueIndex - 1);
    } else if (_mode == PlaybackMode.repeatAll) {
      await _playIndex(_queue.length - 1);
    } else {
      await seek(Duration.zero);
    }
  }

  Future<void> stop() async {
    _requestGeneration++;
    _wantPlaying = false;
    _lyrics = ParsedLyrics.empty;
    _activeLyricIndex = -1;
    await _engine.stop();
    _state = const PlaybackState(status: PlaybackStatus.idle);
    await _mediaSession.updateMetadata(null);
    await _mediaSession.updatePlaybackState(_state);
    notifyListeners();
  }

  Future<void> setVolume(double value) async {
    _volume = value.clamp(0.0, 1.0);
    if (_volume > 0 && _muted) {
      _muted = false;
      await _engine.setMuted(false);
      await _preferences?.setMuted(false);
    }
    await _engine.setVolume(_volume);
    await _preferences?.setVolume(_volume);
    notifyListeners();
  }

  Future<void> toggleMute() async {
    _muted = !_muted;
    await _engine.setMuted(_muted);
    await _preferences?.setMuted(_muted);
    notifyListeners();
  }

  Future<void> cyclePlaybackMode() async {
    const values = PlaybackMode.values;
    _mode = values[(values.indexOf(_mode) + 1) % values.length];
    await _preferences?.setPlaybackMode(_mode.name);
    notifyListeners();
  }

  Future<void> setAudioDevice(String deviceId) async {
    _selectedAudioDevice = deviceId;
    await _engine.setAudioDevice(deviceId);
    await _preferences?.setAudioOutputDevice(deviceId);
    notifyListeners();
  }

  Future<void> _playIndex(
    int index, {
    bool resumeLastPosition = false,
    bool forceRefreshCloudUrl = false,
    Duration? explicitPosition,
  }) async {
    if (index < 0 || index >= _queue.length) return;
    final generation = ++_requestGeneration;
    _queueIndex = index;
    _recoveredCurrentTrack = forceRefreshCloudUrl;
    _wantPlaying = true;

    final track = _queue[index];
    _loadLyricsForTrack(track);

    final startPosition =
        explicitPosition ??
        (resumeLastPosition && _repository != null
            ? Duration(
                milliseconds: await _repository.getLastPositionMs(track.id),
              )
            : Duration.zero);

    if (generation != _requestGeneration || _disposed) return;

    _state = PlaybackState(
      status: PlaybackStatus.loading,
      trackId: track.id,
      position: startPosition,
      duration: track.duration,
    );
    await _mediaSession.updateMetadata(track);
    await _mediaSession.updatePlaybackState(_state);
    notifyListeners();

    try {
      final source = await _resolveSource(
        track,
        forceRefresh: forceRefreshCloudUrl,
      );
      if (generation != _requestGeneration || _disposed) return;

      await _engine.load(source, position: startPosition);
      if (generation != _requestGeneration || _disposed) return;

      if (_wantPlaying) {
        await _engine.play();
      }
      if (generation != _requestGeneration || _disposed) return;

      unawaited(
        _repository?.recordPlayback(
          track.id,
          positionMs: startPosition.inMilliseconds,
          incrementPlayCount: !forceRefreshCloudUrl,
        ),
      );
    } catch (error) {
      if (generation != _requestGeneration || _disposed) return;
      _state = PlaybackState(
        status: PlaybackStatus.error,
        trackId: track.id,
        position: startPosition,
        duration: track.duration,
        errorMessage: error.toString(),
      );
      await _mediaSession.updatePlaybackState(_state);
      notifyListeners();
    }
  }

  Future<PlaybackSource> _resolveSource(
    MusicTrack track, {
    required bool forceRefresh,
  }) async {
    if (track.isLocal) {
      final path = track.filePath.trim();
      if (path.isEmpty || !await File(path).exists()) {
        throw StateError('本地音频文件不存在或无法访问：$path');
      }
      return PlaybackSource(trackId: track.id, uri: Uri.file(path));
    }

    return _cloudGateway.resolvePlayback(
      track.id,
      pickCode: track.pickCode,
      forceRefresh: forceRefresh,
    );
  }

  void _handleEngineState(PlaybackState incoming) {
    if (_disposed) return;
    final track = currentTrack;
    if (track != null &&
        incoming.trackId != null &&
        incoming.trackId != track.id) {
      // Ignore stale events from a previously active track.
      return;
    }

    if (incoming.status == PlaybackStatus.error &&
        track != null &&
        track.isCloud &&
        !_recoveredCurrentTrack) {
      // Short-lived 115 URL may have expired; refresh once and resume position.
      _recoveredCurrentTrack = true;
      _cloudGateway.invalidateDownloadCache(track.id);
      unawaited(
        _playIndex(
          _queueIndex,
          forceRefreshCloudUrl: true,
          explicitPosition: _state.position,
        ),
      );
      return;
    }

    _state = incoming;
    _updateActiveLyric(incoming.position);
    unawaited(_mediaSession.updatePlaybackState(incoming));

    if (track != null && incoming.status == PlaybackStatus.playing) {
      final now = DateTime.now();
      if (now.difference(_lastHistorySave) >= const Duration(seconds: 10)) {
        _lastHistorySave = now;
        unawaited(
          _repository?.recordPlayback(
            track.id,
            positionMs: incoming.position.inMilliseconds,
          ),
        );
      }
    }

    if (incoming.status == PlaybackStatus.completed) {
      unawaited(next(autoAdvance: true));
    }

    notifyListeners();
  }

  void _loadLyricsForTrack(MusicTrack track) {
    _lyrics = LyricsParser.parse(track.lyrics);
    _activeLyricIndex = _lyrics.activeLineIndexAt(Duration.zero);
  }

  void _updateActiveLyric(Duration pos) {
    if (!_lyrics.isSynced) return;
    final nextIdx = _lyrics.activeLineIndexAt(pos);
    if (nextIdx != _activeLyricIndex) {
      _activeLyricIndex = nextIdx;
    }
  }

  @override
  void dispose() {
    _disposed = true;
    unawaited(_engineSub?.cancel());
    unawaited(_mediaSession.dispose());
    super.dispose();
  }
}
