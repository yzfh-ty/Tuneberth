import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';

import '../../../core/backup/backup_restore_identity.dart';
import '../../../core/lifecycle/runtime_graph_lifecycle.dart';
import '../../../core/network/cloud115_gateway.dart';
import '../../../core/storage/app_preferences.dart';
import '../../library/data/tuneberth_library_repository.dart';
import '../../library/domain/lyrics_parser.dart';
import '../../library/domain/music_track.dart';
import '../../library/domain/music_playlist.dart';
import '../../offline/domain/offline_downloads.dart';
import '../data/playback_failure_mapper.dart';
import '../domain/crossfade_control.dart';
import '../domain/playback_engine.dart';
import '../domain/playback_failure.dart';
import '../domain/playback_session_snapshot.dart';
import '../domain/playback_source.dart';
import '../domain/playback_successor_selection.dart';
import '../domain/playback_transition.dart';
import '../domain/system_media_health.dart';
import '../domain/system_media_session.dart';

enum PlaybackMode {
  sequence('顺序播放'),
  repeatAll('列表循环'),
  repeatOne('单曲循环'),
  shuffle('随机播放'),
  shuffleOnce('随机播放 · 不循环'),
  shuffleRepeatOne('随机播放 · 单曲循环');

  const PlaybackMode(this.label);
  final String label;
  bool get isShuffle =>
      this == shuffle || this == shuffleOnce || this == shuffleRepeatOne;
  bool get repeatsOne => this == repeatOne || this == shuffleRepeatOne;
  bool get repeatsAll => this == repeatAll || this == shuffle;
  SystemMediaLoopMode get loopMode => repeatsOne
      ? SystemMediaLoopMode.track
      : repeatsAll
      ? SystemMediaLoopMode.playlist
      : SystemMediaLoopMode.none;

  static PlaybackMode fromName(String raw) {
    return PlaybackMode.values.firstWhere(
      (mode) => mode.name == raw,
      orElse: () => PlaybackMode.repeatAll,
    );
  }
}

/// Native audio changed successfully; only its durable preferences failed.
/// The UI may retry saving the current state without toggling audio again.
final class PlaybackAudioSettingsSaveException implements Exception {
  const PlaybackAudioSettingsSaveException();

  String get message => '音量与静音状态已生效，但设置未能保存，请重试。';
}

/// A producer admitted before retirement may finish only these exact playback
/// handoffs. It expires with its owning callback and cannot reopen admission.
final class PlaybackContinuation {
  PlaybackContinuation._(this._owner);

  final PlaybackCoordinator _owner;
  bool _valid = true;

  void _check() {
    if (!_valid || _owner._disposed || _owner._retirementEventsDrained) {
      throw StateError('播放操作的已接受继续权限已结束');
    }
  }

  Future<void> playQueue(
    List<MusicTrack> tracks, {
    int startIndex = 0,
    bool resumeLastPosition = false,
  }) {
    _check();
    final snapshot = List<MusicTrack>.of(tracks);
    return _owner._runAcceptedSelectionCommand(
      () => _owner._playQueueCommand(
        snapshot,
        startIndex: startIndex,
        resumeLastPosition: resumeLastPosition,
      ),
    );
  }

  Future<T> withLocalSourceRelocation<T>({
    required Set<String> affectedTrackIds,
    required Future<({T value, List<MusicTrack> tracks})> Function() commit,
  }) {
    _check();
    return _owner._trackOperation(
      () => _owner._withAcceptedLocalSourceRelocation(
        affectedTrackIds: affectedTrackIds,
        commit: commit,
      ),
    );
  }

  Future<void> setCrossfadeSettings(CrossfadeSettings settings) {
    _check();
    if (_owner._localSourceRelocation != null) {
      return _owner._runAcceptedSelectionCommand(
        () => _owner._setCrossfadeSettingsCommand(settings),
      );
    }
    return _owner._trackOperation(
      () => _owner._setCrossfadeSettingsCommand(settings),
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
    this._offlineDownloads,
    RuntimeGraphLifecycle? lifecycle,
    Random? random,
  }) : _lifecycle = lifecycle ?? RuntimeGraphLifecycle.active(),
       _random = random ?? Random() {
    _volume = _preferences?.volume ?? 0.7;
    _muted = _preferences?.muted ?? false;
    _mode = PlaybackMode.fromName(_preferences?.playbackMode ?? 'repeatAll');
    _mediaSession.bindControls(
      SystemMediaControls(
        play: play,
        pause: pause,
        stop: stop,
        next: next,
        previous: previous,
        seek: seek,
        skipToQueueItem: playQueueIndex,
        setPlaybackRate: supportsPlaybackRate ? setPlaybackRate : null,
        setVolume: setVolume,
        setLoopMode: setSystemLoopMode,
        setShuffle: setSystemShuffle,
      ),
    );
    _mediaHealthSub = _mediaDiagnostics?.healthChanges.listen((_) {
      if (!_disposed) notifyListeners();
    });
    final successor = _successorControl;
    if (successor != null) {
      _transitionSub = successor.transitions.listen(_handleNativeTransition);
    }
    _outgoingSub = _crossfadeControl?.outgoingPlaybackEnded.listen(
      _handleOutgoingPlaybackEnded,
    );
    _engineSub = _engine.states.listen(_handleEngineState);
    _initialEngineConfig = _applyInitialEngineConfig();
    // A prepared builder observes this result through hydration. It may not
    // attach until other resources finish construction, so handle the error
    // immediately without changing the result returned to that builder.
    _initialEngineConfig.ignore();
  }

  final PlaybackEngine _engine;
  final Cloud115Gateway _cloudGateway;
  final TuneberthLibraryRepository? _repository;
  final AppPreferences? _preferences;
  final SystemMediaSession _mediaSession;
  OfflineDownloads? _offlineDownloads;
  final RuntimeGraphLifecycle _lifecycle;
  final Random _random;
  late final Future<void> _initialEngineConfig;

  /// The unpublished host transfers its download projection only after the
  /// preparation fence has ended. Installing a reference performs no reads or
  /// commands and does not open ordinary playback admission.
  void installOfflineDownloadsForActivation(OfflineDownloads downloads) {
    if (_lifecycle.phase != RuntimeGraphPhase.activating ||
        _disposed ||
        _closeRequested ||
        _retirementAdmission) {
      throw StateError('离线播放依赖只能在候选播放器激活时安装');
    }
    final previous = _offlineDownloads;
    if (previous != null && !identical(previous, downloads)) {
      throw StateError('候选播放器已安装其他离线播放依赖');
    }
    _offlineDownloads = downloads;
  }

  void _requirePreparedActivation() {
    if (_lifecycle.phase != RuntimeGraphPhase.activating ||
        !_preparedHydrated ||
        _disposed ||
        _closeRequested ||
        _retirementAdmission) {
      throw StateError('播放器快照只能在已准备的候选运行图激活时更新');
    }
  }

  /// Refreshes logical rows after maintenance release without selecting,
  /// pruning or loading any queue occurrence. Missing identities require a
  /// host recovery decision rather than silently losing their provenance.
  void refreshPreparedCatalogForActivation(List<MusicTrack> tracks) {
    _requirePreparedActivation();
    final byId = _sessionTrackCatalog(tracks, _restoredTrackReferences);
    final refreshed = <MusicTrack>[];
    for (final track in _queue) {
      final replacement = byId[track.id];
      if (replacement == null) {
        throw StateError('候选播放会话仍有缺失曲目，请先保留其来源');
      }
      refreshed.add(replacement);
    }
    _queue = refreshed;
    final selected = currentTrack;
    if (selected != null) {
      _state = _state.copyWith(
        duration: selected.duration,
        clearDuration: selected.duration == null,
      );
      _loadLyricsForTrack(selected);
      _updateActiveLyric(position);
    }
  }

  /// The host first activates the process media lease, then explicitly awaits
  /// this strict snapshot publication. Errors remain retryable and visible;
  /// this path never opens a source or saves preferences/history.
  Future<void> publishActivationSnapshot() {
    try {
      _requirePreparedActivation();
    } catch (error, stack) {
      return Future.error(error, stack);
    }
    final queue = List<MusicTrack>.unmodifiable(_queue);
    final index = _queueIndex;
    final selected = currentTrack;
    final snapshot = state.copyWith(
      status: selected == null ? PlaybackStatus.idle : PlaybackStatus.paused,
    );
    final next = canGoNext;
    final previous = canGoPrevious;
    return _trackOperation(() async {
      await _mediaSession.updateQueueMetadata(queue, index);
      _requirePreparedActivation();
      await _mediaSession.updateMetadata(selected);
      _requirePreparedActivation();
      await _publishMediaSettings(strict: true);
      _requirePreparedActivation();
      await _mediaSession.updatePlaybackState(
        snapshot,
        canGoNext: next,
        canGoPrevious: previous,
      );
      _requirePreparedActivation();
    });
  }

  StreamSubscription<PlaybackState>? _engineSub;
  StreamSubscription<PlaybackTransition>? _transitionSub;
  StreamSubscription<OutgoingPlaybackEnded>? _outgoingSub;
  StreamSubscription<SystemMediaHealth>? _mediaHealthSub;
  final _historyGenerations = <String, int>{};
  final _historyWriteVersions = <String, int>{};
  final _removedHistoryIds = <String>{};
  final _historySuppressions = <int, Set<Object>>{};
  final _confirmedHistoryRemoval = Object();
  final _outgoingHistory =
      Map<Object, ({MusicTrack track, int generation})>.identity();

  List<MusicTrack> _queue = const [];
  Map<String, RestoredTrackReference> _restoredTrackReferences = const {};
  int _queueIndex = -1;
  PlaybackState _state = const PlaybackState(status: PlaybackStatus.idle);
  PlaybackFailure? _playbackFailure;
  PlaybackMode _mode = PlaybackMode.repeatAll;
  double _volume = 0.7;
  bool _muted = false;
  List<AudioOutputDeviceInfo> _audioDevices = const [];
  Future<void>? _audioDeviceRefreshOperation;
  String? _audioDevicesError;
  String _selectedAudioDevice = '';
  ({String id, bool persist})? _requestedAudioDevice;
  String? _lastRequestedAudioDevice;
  Future<void>? _audioDeviceOperation;
  String? _audioDeviceError;
  int _audioDeviceRequestVersion = 0;
  double _playbackRate = 1;
  ({double rate, bool persist})? _requestedPlaybackRate;
  Future<void>? _playbackRateOperation;
  String? _playbackRateError;
  int _playbackRateRequestVersion = 0;

  ParsedLyrics _lyrics = ParsedLyrics.empty;
  int _activeLyricIndex = -1;

  int _requestGeneration = 0;
  int? _loadingGeneration;
  bool _recoveredCurrentTrack = false;
  bool _wantPlaying = false;
  DateTime _lastHistorySave = DateTime.fromMillisecondsSinceEpoch(0);
  bool _disposed = false;
  Future<void>? _closing;
  bool _nonMediaCloseConfirmed = false;

  /// True only after accepted controls, persistence, history and native event
  /// subscriptions have drained. A later optional OS-session failure is safe
  /// to report after the graph owner closes its actual player resources.
  bool get hasDrainedNonMediaOperations => _nonMediaCloseConfirmed;
  Future<void> _pendingPersistence = Future.value();
  Future<void> _pendingHistory = Future.value();
  Future<void> _pendingSourcePause = Future.value();
  int _historyCountedGeneration = -1;
  bool _recoveringPlayback = false;
  Duration _lyricOffset = Duration.zero;
  DateTime _lastSessionSave = DateTime.fromMillisecondsSinceEpoch(0);
  bool _selectionNeedsLoad = false;
  final List<String> _shuffleHistory = [];
  final List<String> _shuffleRemaining = [];
  final List<String> _nextUp = [];
  int _shuffleCursor = -1;
  Timer? _sleepTimer;
  DateTime? _sleepDeadline;
  bool _sleepAfterTrack = false;
  int _queueRevision = 0;
  int _successorGeneration = 0;
  int? _preparingSuccessor;
  int? _attemptedSuccessor;
  PlaybackSuccessorSelection? _nextSelection;
  SuccessorPlan? _successorPlan;
  PlaybackSuccessorSelection? _successorSelection;
  Future<void> _pendingSuccessorCleanup = Future.value();
  Future<void> _pendingCrossfadeSettings = Future.value();
  int _crossfadeSettingsChanges = 0;
  final _activeSelectionCommands = <Future<void>>{};
  final _activeOperations = <Future<void>>{};
  final _deferredRelocationCommands = <Future<void> Function()>[];
  final _retiredRelocationOccurrences = <Object>[];
  final _relocatedLocalTracks = <String, MusicTrack>{};
  Future<void>? _localSourceRelocation;
  bool _relocationPersistenceSuspended = false;
  bool _relocationSourceFrozen = false;
  bool _closeRequested = false;
  bool _preparedHydrated = false;
  bool _retirementAdmission = false;
  bool _retirementEventsDrained = false;
  Future<void>? _retirementCancellation;
  Future<void>? _retirementDrain;
  final _historyPersistenceFailures =
      <String, ({Object error, StackTrace stack, bool increment})>{};
  int _notificationDepth = 0;

  /// Stops new graph-local commands synchronously while retaining the right of
  /// already accepted work to finish its native and durable acknowledgements.
  /// This never restores an old selection or replays a relocation snapshot.
  void beginRetirement() {
    if (_retirementAdmission || _disposed) return;
    _retirementAdmission = true;
    _sleepTimer?.cancel();
    _sleepTimer = null;
    _sleepDeadline = null;
    _sleepAfterTrack = false;
    final completion = Completer<void>();
    _retirementCancellation = completion.future;
    completion.future.ignore();
    // Install the shared cancellation before invoking a reentrant native API.
    Future<void>.sync(() => _invalidateSuccessor(throwOnFailure: true))
        .then(completion.complete, onError: completion.completeError);
  }

  /// Confirms the old graph has no remaining playback writers. The engine and
  /// its media lease are intentionally retained until ordinary graph disposal.
  Future<void> drainForRetirement() {
    final existing = _retirementDrain;
    if (existing != null) return existing;
    final completion = Completer<void>();
    _retirementDrain = completion.future;
    completion.future.ignore();
    beginRetirement();
    unawaited(
      _drainForRetirement().then(
        completion.complete,
        onError: completion.completeError,
      ),
    );
    return completion.future;
  }

  Future<void> _drainForRetirement() async {
    await _initialEngineConfig.catchError((Object _) {});
    // The relocation owns its queued, already admitted private commands. Keep
    // its gate intact rather than replaying those controls through admission.
    await _localSourceRelocation;
    await _drainOperations();
    await _retirementCancellation;
    await _pendingCrossfadeSettings;
    await _audioDeviceOperation?.catchError((Object _) {});
    await _audioDeviceRefreshOperation;
    await _playbackRateOperation?.catchError((Object _) {});
    await _pendingSourcePause;
    // Accepted selections may have loaded or resumed while they drained. Only
    // now withdraw audible intent, after their last native acknowledgement.
    _wantPlaying = false;
    if (_lifecycle.canPersist && currentTrack != null && !_selectionNeedsLoad) {
      await _engine.pause();
    }
    await _crossfadeControl?.finishOutgoingPlayback();
    await _drainOperations();
    await Future.wait([
      if (_engineSub != null) _engineSub!.cancel(),
      if (_transitionSub != null) _transitionSub!.cancel(),
      if (_outgoingSub != null) _outgoingSub!.cancel(),
      if (_mediaHealthSub != null) _mediaHealthSub!.cancel(),
    ]);
    _engineSub = null;
    _transitionSub = null;
    _outgoingSub = null;
    _mediaHealthSub = null;
    _retirementEventsDrained = true;
    await _drainOperations();
    _saveCurrentHistory();
    await Future.wait([
      _persistSession(requireConfirmation: true),
      _pendingHistory,
      _pendingSuccessorCleanup,
      _pendingSourcePause,
    ]);
    if (_historyPersistenceFailures.isNotEmpty) {
      final failure = _historyPersistenceFailures.values.first;
      Error.throwWithStackTrace(failure.error, failure.stack);
    }
  }

  /// Register at the producer's synchronous acceptance boundary, before any
  /// file picker, import or settings queue await. Retirement owns this complete
  /// callback, including a delayed handoff to the private playback commands.
  Future<T> withAcceptedContinuation<T>(
    Future<T> Function(PlaybackContinuation continuation) work,
  ) => _acceptOperation(() async {
    final continuation = PlaybackContinuation._(this);
    try {
      return await work(continuation);
    } finally {
      continuation._valid = false;
    }
  });

  /// Reserves the selection synchronously while a short library transaction
  /// changes local paths. Accepted controls run in order after the new sources
  /// are installed. The callback must not call public playback controls.
  Future<T> withLocalSourceRelocation<T>({
    required Set<String> affectedTrackIds,
    required Future<({T value, List<MusicTrack> tracks})> Function() commit,
  }) {
    if (!_lifecycle.isActive || _retirementAdmission) {
      return Future<T>.error(StateError('播放器运行图尚未激活或正在关闭'));
    }
    if (_disposed || _closeRequested) {
      return Future<T>.error(StateError('播放器已关闭'));
    }
    return _withAcceptedLocalSourceRelocation(
      affectedTrackIds: affectedTrackIds,
      commit: commit,
    );
  }

  Future<T> _withAcceptedLocalSourceRelocation<T>({
    required Set<String> affectedTrackIds,
    required Future<({T value, List<MusicTrack> tracks})> Function() commit,
  }) {
    if (_localSourceRelocation != null) {
      return Future<T>.error(StateError('已有音乐目录正在重新定位'));
    }
    final affected = Set<String>.of(affectedTrackIds);
    final gate = Completer<void>();
    _localSourceRelocation = gate.future;
    final operation = _relocateLocalSources(affected, commit);
    return operation.whenComplete(() async {
      // Keep the gate installed while replaying: a command received while an
      // earlier accepted control awaits native I/O belongs after that control.
      try {
        while (_deferredRelocationCommands.isNotEmpty) {
          await _deferredRelocationCommands.removeAt(0)();
        }
      } finally {
        _localSourceRelocation = null;
        gate.complete();
        if (!_disposed && !_closeRequested) _maybePrepareSuccessor();
      }
    });
  }

  Future<T> _relocateLocalSources<T>(
    Set<String> affected,
    Future<({T value, List<MusicTrack> tracks})> Function() commit,
  ) async {
    await Future.wait([
      _initialEngineConfig,
      for (final operation in _activeSelectionCommands.toList())
        operation.catchError((Object _) {}),
      _pendingCrossfadeSettings,
      if (_audioDeviceOperation != null)
        _audioDeviceOperation!.catchError((Object _) {}),
      if (_playbackRateOperation != null)
        _playbackRateOperation!.catchError((Object _) {}),
    ]);
    // Native cancellation can synchronously reconcile a boundary which already
    // crossed. Snapshot the actual selection only after that reconciliation.
    await _invalidateSuccessor(throwOnFailure: true);
    await _crossfadeControl?.finishOutgoingPlayback();
    await _pendingSourcePause;
    final selected = currentTrack;
    final savedIndex = _queueIndex;
    var savedPosition = position;
    final savedWantPlaying = _wantPlaying;
    final savedStatus = status;
    final savedNeedsLoad = _selectionNeedsLoad;
    final counted = _historyCountedGeneration == _requestGeneration;
    final savedNextUp = List<String>.of(_nextUp);
    final savedShuffleHistory = List<String>.of(_shuffleHistory);
    final savedShuffleRemaining = List<String>.of(_shuffleRemaining);
    final savedShuffleCursor = _shuffleCursor;
    final savedNextSelection = _nextSelection;
    final reloadCurrent =
        selected != null &&
        selected.isLocal &&
        affected.contains(selected.id) &&
        !savedNeedsLoad &&
        savedStatus != PlaybackStatus.idle &&
        savedStatus != PlaybackStatus.completed;
    var paused = false;
    var committed = false;
    try {
      if (reloadCurrent) {
        await _engine.pause();
        paused = true;
        // Deliver the acknowledged pause's queued timeline before freezing it.
        await Future<void>.value();
        savedPosition = position;
      }
      _saveCurrentHistory();
      await Future.wait([_persistSession(), _pendingHistory]);
      _relocationPersistenceSuspended = true;
      _relocationSourceFrozen = reloadCurrent;
      final result = await commit();
      committed = true;
      final byId = {for (final track in result.tracks) track.id: track};
      if (_queue.any(
        (track) =>
            track.isLocal &&
            affected.contains(track.id) &&
            (!byId.containsKey(track.id) || !byId[track.id]!.isLocal),
      )) {
        throw StateError('目录已更新，但播放列表无法恢复，请重新选择音频');
      }
      _queue = [
        for (final track in _queue)
          track.isLocal && !track.isTemporary ? byId[track.id] ?? track : track,
      ];
      for (final id in affected) {
        final replacement = byId[id];
        if (replacement != null) _relocatedLocalTracks[id] = replacement;
      }
      _relocationPersistenceSuspended = false;
      if (reloadCurrent) {
        final oldOccurrence = _successorControl?.currentOccurrence?.token;
        if (oldOccurrence != null) {
          _retiredRelocationOccurrences.add(oldOccurrence);
          if (_retiredRelocationOccurrences.length > 64) {
            _retiredRelocationOccurrences.removeAt(0);
          }
        }
        _relocationSourceFrozen = false;
        await _playIndex(
          savedIndex,
          explicitPosition: savedPosition,
          autoplay: savedWantPlaying,
          rememberShuffle: false,
          recovering: counted,
          preserveHistorySuppression: true,
        );
        if (counted) {
          // A failed transport reopen still belongs to the already-counted
          // logical play. A later explicit retry must not count it again.
          _historyCountedGeneration = _requestGeneration;
        }
        if (status == PlaybackStatus.error) {
          throw StateError('目录已更新，但当前音频恢复失败，请重试');
        }
      } else {
        final track = currentTrack;
        if (track != null) {
          _loadLyricsForTrack(track);
          _updateActiveLyric(position);
        }
        await _publishMediaQueue();
        if (!_disposed) notifyListeners();
      }
      return result.value;
    } catch (_) {
      // After commit succeeds the old paths are no longer authoritative. Only
      // a rejected transaction may resume the original native source.
      if (!committed && paused) {
        _relocationSourceFrozen = false;
        _wantPlaying = savedWantPlaying;
        if (savedWantPlaying) {
          try {
            await _engine.play();
          } catch (error) {
            _playbackFailure = _classifyFailure(error);
            _state = _state.copyWith(
              status: PlaybackStatus.error,
              errorMessage: _playbackFailure!.message,
            );
          }
        }
      }
      rethrow;
    } finally {
      _relocationPersistenceSuspended = false;
      _relocationSourceFrozen = false;
      // A source reload is not a queue edit or a new shuffle draw.
      _nextUp
        ..clear()
        ..addAll(savedNextUp);
      _shuffleHistory
        ..clear()
        ..addAll(savedShuffleHistory);
      _shuffleRemaining
        ..clear()
        ..addAll(savedShuffleRemaining);
      _shuffleCursor = savedShuffleCursor;
      _nextSelection = savedNextSelection;
      _saveCurrentHistory();
      await Future.wait([_persistSession(), _pendingHistory]);
    }
  }

  Future<void> _runSelectionCommand(FutureOr<void> Function() command) {
    if (_disposed || _closeRequested) return Future<void>.value();
    if (_retirementAdmission) {
      return Future<void>.error(StateError('播放器正在退休，不能接收新的播放操作'));
    }
    if (!_lifecycle.isActive) {
      return Future<void>.error(StateError('播放器运行图尚未激活或正在关闭'));
    }
    return _runAcceptedSelectionCommand(command);
  }

  Future<void> _runAcceptedSelectionCommand(FutureOr<void> Function() command) {
    if (_localSourceRelocation != null) {
      final completion = Completer<void>();
      _deferredRelocationCommands.add(() async {
        try {
          await _executeSelectionCommand(command);
          completion.complete();
        } catch (error, stack) {
          completion.completeError(error, stack);
        }
      });
      return completion.future;
    }
    return _executeSelectionCommand(command);
  }

  /// Registers before invoking external code, including synchronous engine and
  /// listener callbacks. Return the original future: coalesced native setters
  /// deliberately share their acknowledgement with every accepted caller.
  Future<T> _trackOperation<T>(Future<T> Function() command) {
    final completion = Completer<void>();
    final lease = completion.future;
    _activeOperations.add(lease);
    void release() {
      _activeOperations.remove(lease);
      completion.complete();
    }

    try {
      final operation = command();
      unawaited(
        operation.then<void>(
          (_) => release(),
          onError: (Object _, StackTrace _) => release(),
        ),
      );
      return operation;
    } catch (_) {
      release();
      rethrow;
    }
  }

  Future<T> _acceptOperation<T>(Future<T> Function() command) {
    if (!_lifecycle.isActive || _retirementAdmission) {
      return Future<T>.error(StateError('播放器运行图尚未激活或正在关闭'));
    }
    if (_disposed || _closeRequested) {
      return Future<T>.error(StateError('播放器已关闭'));
    }
    return _trackOperation(command);
  }

  Future<void> _drainOperations() async {
    // An accepted operation may start background cleanup after an await. Its
    // lease owns that handoff, so drain to quiescence instead of one snapshot.
    while (_activeOperations.isNotEmpty) {
      await Future.wait(_activeOperations.toList());
    }
  }

  Future<void> _executeSelectionCommand(FutureOr<void> Function() command) =>
      _trackOperation(() => _executeTrackedSelectionCommand(command));

  Future<void> _executeTrackedSelectionCommand(
    FutureOr<void> Function() command,
  ) {
    final completion = Completer<void>();
    final operation = completion.future;
    // Register before invoking the command: synchronous listener callbacks may
    // start relocation and must wait for this already accepted operation.
    _activeSelectionCommands.add(operation);
    unawaited(
      operation.then<void>(
        (_) {
          _activeSelectionCommands.remove(operation);
        },
        onError: (Object _, StackTrace _) {
          _activeSelectionCommands.remove(operation);
        },
      ),
    );
    Future<void>.sync(command)
        .then(completion.complete, onError: completion.completeError);
    return operation;
  }

  void _runSynchronousSelectionCommand(void Function() command) {
    if (_disposed || _closeRequested) return;
    if (_retirementAdmission) throw StateError('播放器正在退休，不能接收新的播放操作');
    _lifecycle.requireActive();
    unawaited(
      _runSelectionCommand(command).catchError((Object error) {
        debugPrint('播放操作失败：${error.runtimeType}');
      }),
    );
  }

  MusicTrack _currentLocalSource(MusicTrack track) {
    if (!track.isLocal || track.isTemporary) return track;
    final replacement = _relocatedLocalTracks[track.id];
    if (replacement == null) return track;
    // Controls already accepted by the gate can hold a pre-commit UI object.
    // Its logical identity is current, but its old location is not.
    if (track.filePath != replacement.filePath ||
        track.sourceId != replacement.sourceId) {
      return replacement;
    }
    _relocatedLocalTracks[track.id] = track;
    return track;
  }

  SuccessorPlaybackControl? get _successorControl =>
      _engine is SuccessorPlaybackControl
      ? _engine as SuccessorPlaybackControl
      : null;

  CrossfadeControl? get _crossfadeControl =>
      _engine is CrossfadeControl ? _engine as CrossfadeControl : null;

  List<MusicTrack> get queue => List<MusicTrack>.unmodifiable(_queue);
  int get queueIndex => _queueIndex;
  MusicTrack? get currentTrack =>
      (_queueIndex >= 0 && _queueIndex < _queue.length)
      ? _queue[_queueIndex]
      : null;

  PlaybackState get state => _state.copyWith(playbackRate: _playbackRate);
  PlaybackStatus get status => _state.status;
  bool get isPlaying => _state.status == PlaybackStatus.playing;
  bool get isLoading => _state.status == PlaybackStatus.loading;
  bool get hasTrack => currentTrack != null;
  Duration get position => _state.position;
  Duration get duration =>
      _state.duration ?? currentTrack?.duration ?? Duration.zero;
  String? get errorMessage => _state.errorMessage;
  PlaybackFailure? get playbackFailure => _playbackFailure;

  PlaybackMode get mode => _mode;
  double get volume => _volume;
  bool get muted => _muted;
  List<AudioOutputDeviceInfo> get audioDevices =>
      List<AudioOutputDeviceInfo>.unmodifiable(_audioDevices);
  bool get isRefreshingAudioDevices => _audioDeviceRefreshOperation != null;
  String? get audioDevicesError => _audioDevicesError;
  String get selectedAudioDevice => _selectedAudioDevice;
  bool get isUpdatingAudioDevice => _audioDeviceOperation != null;
  String? get audioDeviceError => _audioDeviceError;
  bool get supportsPlaybackRate =>
      _engine is PlaybackRateControl &&
      (_engine as PlaybackRateControl).supportsPlaybackRate;
  double get playbackRate => _playbackRate;
  bool get isUpdatingPlaybackRate => _playbackRateOperation != null;
  String? get playbackRateError => _playbackRateError;

  SystemMediaDiagnostics? get _mediaDiagnostics =>
      _mediaSession is SystemMediaDiagnostics
      ? _mediaSession as SystemMediaDiagnostics
      : null;

  SystemMediaHealth? get systemMediaHealth => _mediaDiagnostics?.health;

  Future<void> reconnectSystemMedia() {
    if (_disposed || _closeRequested) return Future.value();
    return _acceptOperation(_reconnectSystemMedia);
  }

  Future<void> _reconnectSystemMedia() async {
    if (_disposed || _mediaDiagnostics?.health.canReconnect != true) return;
    try {
      await _mediaDiagnostics!.reconnect();
    } catch (error) {
      debugPrint('系统媒体控制重连失败：${error.runtimeType}');
    }
  }

  Future<void> republishSystemMedia() {
    if (_disposed || _closeRequested) return Future.value();
    return _acceptOperation(_republishSystemMedia);
  }

  Future<void> _republishSystemMedia() async {
    if (_disposed || _mediaDiagnostics?.health.canRepublish != true) return;
    try {
      await _mediaDiagnostics!.republishLatest();
    } catch (error) {
      debugPrint('系统媒体信息重发失败：${error.runtimeType}');
    }
  }

  ParsedLyrics get lyrics => _lyrics;
  int get activeLyricIndex => _activeLyricIndex;
  Duration get lyricOffset => _lyricOffset;
  DateTime? get sleepDeadline => _sleepDeadline;
  bool get sleepAfterCurrentTrack => _sleepAfterTrack;

  bool get canGoPrevious =>
      _queue.isNotEmpty &&
      ((_mode.isShuffle ? _shuffleCursor > 0 : _queueIndex > 0) ||
          (!_mode.isShuffle && _mode.repeatsAll) ||
          position.inSeconds > 3);

  bool get canGoNext =>
      _queue.isNotEmpty &&
      (_mode.isShuffle
          ? _mode.repeatsAll ||
                _shuffleHistory
                    .skip(_shuffleCursor + 1)
                    .any((id) => _queue.any((t) => t.id == id)) ||
                _shuffleRemaining.any(
                  (id) =>
                      id != currentTrack?.id && _queue.any((t) => t.id == id),
                )
          : _queueIndex < _queue.length - 1 || _mode.repeatsAll);

  Future<void> _applyInitialEngineConfig() async {
    final rateVersion = _playbackRateRequestVersion;
    final deviceVersion = _audioDeviceRequestVersion;
    final savedDevice = _preferences?.audioOutputDevice ?? '';
    try {
      await _engine.setVolume(_volume);
      if (_disposed) return;
      await _engine.setMuted(_muted);
    } catch (error) {
      if (!_lifecycle.canPersist) rethrow;
      debugPrint('恢复音频设置失败：${error.runtimeType}');
    }
    // A saved device is an intent until the engine accepts it. A user choice
    // made while volume/mute restoration was pending supersedes that intent.
    if (!_disposed &&
        savedDevice.isNotEmpty &&
        deviceVersion == _audioDeviceRequestVersion) {
      try {
        await _setAudioDevice(savedDevice, persist: false);
      } catch (_) {
        if (!_lifecycle.canPersist) rethrow;
        // The settings screen exposes a safe error and an explicit retry.
      }
    }
    // Keep volume/mute restoration first. A user selection made while those
    // operations are pending supersedes the saved startup rate.
    if (!_disposed &&
        supportsPlaybackRate &&
        rateVersion == _playbackRateRequestVersion) {
      try {
        await _setPlaybackRateCommand(
          _preferences?.playbackRate ?? 1,
          persist: false,
        );
      } catch (error) {
        if (!_lifecycle.canPersist) rethrow;
        debugPrint('恢复播放倍速失败：${error.runtimeType}');
      }
    }
    if (!_disposed) await _trackOperation(_refreshAudioDevicesCommand);
    if (!_disposed && _lifecycle.isActive) await _publishMediaSettings();
  }

  Future<List<({MusicTrack track, PlayHistoryEntry entry})>> recentHistory() =>
      _acceptOperation(_recentHistory);

  Future<List<({MusicTrack track, PlayHistoryEntry entry})>>
  _recentHistory() async {
    await _pendingHistory;
    final repo = _repository;
    if (repo == null) return [];
    final entries = await repo.getRecentHistory(limit: 100);
    final tracks = await repo.loadAllRawTracks();
    final byId = {for (final track in tracks) track.id: track};
    return [
      for (final entry in entries)
        if (byId.containsKey(entry.trackId))
          (track: byId[entry.trackId]!, entry: entry),
    ];
  }

  /// Removes this track's history without stopping or changing its queue item.
  /// Later events from this occurrence cannot recreate the removed history.
  Future<void> removeHistory(String trackId) =>
      _acceptOperation(() => _removeHistory(trackId));

  /// Clears all stored history, including entries outside the recent 100.
  /// Current and outgoing occurrences cannot repopulate it with later flushes.
  Future<void> clearHistory() => _acceptOperation(() => _removeHistory(null));

  Future<void> _removeHistory(String? trackId) {
    final repo = _repository;
    if (_disposed || repo == null) {
      return Future<void>.error(StateError('播放历史暂不可用，请重试'));
    }
    _pruneHistorySuppressions();
    final removal = Object();
    final current = currentTrack;
    final generations = <int>{
      if (current != null && (trackId == null || current.id == trackId))
        _requestGeneration,
      for (final outgoing in _outgoingHistory.values)
        if (trackId == null || outgoing.track.id == trackId)
          outgoing.generation,
    };
    for (final generation in generations) {
      (_historySuppressions[generation] ??= {}).add(removal);
    }
    // Older queued/in-flight writes finish before DELETE. Future events for
    // the suppressed occurrences cannot enqueue writes behind this barrier.
    // Keeping those older writes also preserves their play count if DELETE fails.
    final deleting = _pendingHistory.then((_) async {
      try {
        if (trackId == null) {
          await repo.clearHistory();
          _historyPersistenceFailures.clear();
        } else {
          await repo.removeHistory(trackId);
          _historyPersistenceFailures.remove(trackId);
        }
        _finishHistoryRemoval(removal, committed: true);
      } catch (_) {
        _finishHistoryRemoval(removal, committed: false);
        throw StateError(trackId == null ? '清空播放历史失败，请重试' : '删除播放历史失败，请重试');
      }
    });
    // Callers receive the mutation error; later reads/writes and close still
    // drain a usable tail rather than inheriting a rejected deletion future.
    _pendingHistory = deleting.then<void>((_) {}, onError: (Object _) {});
    return deleting;
  }

  void _finishHistoryRemoval(Object removal, {required bool committed}) {
    _historySuppressions.removeWhere((_, removals) {
      if (removals.remove(removal) && committed) {
        removals.add(_confirmedHistoryRemoval);
      }
      return removals.isEmpty;
    });
  }

  void _pruneHistorySuppressions() {
    final active = <int>{
      _requestGeneration,
      for (final outgoing in _outgoingHistory.values) outgoing.generation,
    };
    _historySuppressions.removeWhere(
      (generation, _) => !active.contains(generation),
    );
  }

  void _recordHistory(
    MusicTrack track,
    Duration position, {
    bool increment = false,
    int? expectedGeneration,
  }) {
    if (!_lifecycle.canPersist) return;
    final repo = _repository;
    final generation = expectedGeneration ?? _requestGeneration;
    if (repo == null ||
        track.isTemporary ||
        _removedHistoryIds.contains(track.id) ||
        (_historySuppressions[generation]?.isNotEmpty ?? false)) {
      return;
    }
    final writeVersion = _historyWriteVersions[track.id] ?? 0;
    _pendingHistory = _pendingHistory
        .then((_) async {
          if (_removedHistoryIds.contains(track.id) ||
              writeVersion != (_historyWriteVersions[track.id] ?? 0)) {
            return;
          }
          // An old repeat-one tail must not replace a newer occurrence's
          // progress, even when this write waited behind earlier SQLite IO.
          if (expectedGeneration != null &&
              _historyGenerations[track.id] != expectedGeneration) {
            return;
          }
          await repo.recordPlayback(
            track.id,
            positionMs: position.inMilliseconds.clamp(0, 31536000000),
            incrementPlayCount: increment,
          );
          // A later absolute progress assignment supersedes old progress, but
          // cannot prove whether an earlier additive play-count COMMIT landed.
          // Never replay that increment or certify it through a different write.
          if (_historyPersistenceFailures[track.id]?.increment != true) {
            _historyPersistenceFailures.remove(track.id);
          }
        })
        .catchError((Object error, StackTrace stack) {
          final previous = _historyPersistenceFailures[track.id];
          if (previous?.increment != true) {
            _historyPersistenceFailures[track.id] = (
              error: error,
              stack: stack,
              increment: increment,
            );
          }
          debugPrint('播放历史保存失败：${error.runtimeType}');
        });
  }

  void _saveCurrentHistory() {
    final track = currentTrack;
    if (track != null &&
        track.id == _state.trackId &&
        _historyCountedGeneration == _requestGeneration) {
      _recordHistory(
        track,
        status == PlaybackStatus.completed ? Duration.zero : position,
      );
    }
  }

  Future<void> setLyricOffset(Duration offset) =>
      _runSelectionCommand(() => _setLyricOffsetCommand(offset));

  Future<void> _setLyricOffsetCommand(Duration offset) async {
    final id = currentTrack?.id;
    if (id == null) return;
    _lyricOffset = Duration(
      milliseconds: offset.inMilliseconds.clamp(-30000, 30000),
    );
    _updateActiveLyric(position);
    notifyListeners();
    if (_lifecycle.canPersist) {
      await _preferences?.setLyricOffset(id, _lyricOffset);
    }
  }

  Future<void> seekLyric(Duration timestamp) => seek(timestamp + _lyricOffset);

  Future<void> refreshAudioDevices() {
    if (_disposed || _closeRequested) return Future.value();
    if (_retirementAdmission) {
      return Future.error(StateError('播放器正在退休，不能刷新音频设备'));
    }
    if (!_lifecycle.isActive) {
      return Future.error(StateError('播放器运行图尚未激活或正在关闭'));
    }
    return _trackOperation(_refreshAudioDevicesCommand);
  }

  Future<void> _refreshAudioDevicesCommand() {
    final pending = _audioDeviceRefreshOperation;
    if (pending != null) return pending;
    final completion = Completer<void>();
    _audioDeviceRefreshOperation = completion.future;
    notifyListeners();
    unawaited(_refreshAudioDevices(completion));
    return completion.future;
  }

  Future<void> _refreshAudioDevices(Completer<void> completion) async {
    try {
      final devices = await _engine.listAudioDevices();
      if (!_disposed) {
        if (devices.isEmpty) {
          _audioDevicesError = '未检测到可用音频输出设备，请连接设备后刷新';
        } else {
          _audioDevices = devices;
          _audioDevicesError = null;
        }
      }
    } catch (_) {
      if (!_disposed) {
        _audioDevicesError = '无法读取音频输出设备，请重试刷新';
      }
    } finally {
      _audioDeviceRefreshOperation = null;
      if (!_disposed) notifyListeners();
      completion.complete();
    }
  }

  /// Restores a paused selection without opening a file, networking or autoplay.
  Future<void> restoreSession({
    List<MusicTrack>? availableTracks,
    Map<String, RestoredTrackReference> trackReferences = const {},
  }) {
    final snapshot = availableTracks == null
        ? null
        : List<MusicTrack>.of(availableTracks);
    final references = Map<String, RestoredTrackReference>.of(trackReferences);
    return _runSelectionCommand(
      () => _restoreSessionCommand(
        availableTracks: snapshot,
        trackReferences: references,
      ),
    );
  }

  /// Hydrates an unpublished graph from a validated durable session. Nothing in
  /// this path reads a media source, publishes OS metadata or rewrites storage.
  /// A missing logical row is a recoverable preparation error: silently pruning
  /// it here would destroy provenance that the restore journal still owns.
  Future<void> hydratePreparedSession({
    required PlaybackSessionSnapshot? snapshot,
    required List<MusicTrack> tracks,
    Map<String, RestoredTrackReference> trackReferences = const {},
  }) async {
    if (!_lifecycle.isPrepared ||
        _disposed ||
        _closeRequested ||
        _preparedHydrated ||
        _queue.isNotEmpty) {
      throw StateError('播放会话只能在候选运行图准备时恢复一次');
    }
    final references = Map<String, RestoredTrackReference>.of(trackReferences);
    final byId = _sessionTrackCatalog(List<MusicTrack>.of(tracks), references);
    final validated = snapshot == null
        ? null
        : PlaybackSessionSnapshot.tryDecode(snapshot.encode());
    if (snapshot != null && validated == null) {
      throw StateError('待恢复的播放会话无效');
    }
    if (validated != null &&
        validated.queueIds.any((id) => !byId.containsKey(id))) {
      throw StateError('待恢复会话包含缺失曲目，需先保留其来源再继续恢复');
    }
    // Reserve before awaiting native settings, including synchronous reentry.
    _preparedHydrated = true;
    await _initialEngineConfig;
    if (!_lifecycle.isPrepared || _disposed || _closeRequested) {
      throw StateError('播放会话候选准备已结束');
    }
    _restoredTrackReferences = references;
    if (validated == null) return;
    _queue = [for (final id in validated.queueIds) byId[id]!];
    _queueIndex = validated.currentIndex;
    _selectionNeedsLoad = true;
    _wantPlaying = false;
    final track = currentTrack!;
    _state = PlaybackState(
      status: PlaybackStatus.paused,
      trackId: track.id,
      position: validated.position,
      duration: track.duration,
      playbackRate: _playbackRate,
    );
    _loadLyricsForTrack(track);
    _updateActiveLyric(validated.position);
    _nextUp
      ..clear()
      ..addAll(validated.nextUpIds);
    _shuffleHistory.clear();
    _shuffleRemaining.clear();
    final shuffle = validated.shuffle;
    if (shuffle != null) {
      _shuffleHistory.addAll(shuffle.historyIds);
      _shuffleRemaining.addAll(shuffle.remainingIds);
      _shuffleCursor = shuffle.cursor;
    } else {
      _shuffleCursor = -1;
      _shuffleRemaining.addAll(validated.queueIds.toSet());
      _rememberShuffle(track.id);
    }
  }

  Future<void> _restoreSessionCommand({
    List<MusicTrack>? availableTracks,
    required Map<String, RestoredTrackReference> trackReferences,
  }) async {
    final snapshot = _preferences?.playbackSession;
    if (snapshot == null || _disposed || _queue.isNotEmpty) return;
    final generation = _requestGeneration;
    final tracks = availableTracks ?? await _repository?.loadAllRawTracks();
    if (tracks == null || _disposed || generation != _requestGeneration) return;
    final byId = _sessionTrackCatalog(tracks, trackReferences);
    final retainedIndices = [
      for (var index = 0; index < snapshot.queueIds.length; index++)
        if (byId.containsKey(snapshot.queueIds[index])) index,
    ];
    _restoredTrackReferences = trackReferences;
    _queue = [
      for (final index in retainedIndices) byId[snapshot.queueIds[index]]!,
    ];
    if (_queue.isEmpty) {
      await _persistSession();
      return;
    }
    // A queue can contain the same library ID more than once. Map the saved
    // occurrence through pruning instead of selecting its first matching ID.
    final restoredIndex = retainedIndices.indexOf(snapshot.currentIndex);
    _queueIndex = restoredIndex < 0 ? 0 : restoredIndex;
    final track = currentTrack!;
    var position = restoredIndex < 0 ? Duration.zero : snapshot.position;
    if (track.duration != null && position >= track.duration!) {
      position = Duration.zero;
    }
    _selectionNeedsLoad = true;
    _state = PlaybackState(
      status: PlaybackStatus.paused,
      trackId: track.id,
      position: position,
      duration: track.duration,
    );
    _loadLyricsForTrack(track);
    _updateActiveLyric(position);
    _resetShuffle();
    final knownIds = _queue.map((item) => item.id).toSet();
    _nextUp
      ..clear()
      ..addAll(
        snapshot.nextUpIds.where(
          (id) => knownIds.contains(id) && id != track.id,
        ),
      );
    final shuffle = snapshot.shuffle;
    if (_mode.isShuffle && restoredIndex >= 0 && shuffle != null) {
      _shuffleHistory.addAll(shuffle.historyIds.where(knownIds.contains));
      _shuffleCursor =
          shuffle.historyIds
              .take(shuffle.cursor + 1)
              .where(knownIds.contains)
              .length -
          1;
      _shuffleRemaining
        ..clear()
        ..addAll(shuffle.remainingIds.where(knownIds.contains));
    } else {
      _rememberShuffle(track.id);
    }
    await _publishMediaQueue(track: track);
    await _persistSession();
    if (!_disposed) notifyListeners();
  }

  /// Resolves logical identities without opening their media sources. A
  /// persistent reference can supply an in-memory missing-row projection, but
  /// can never bless an unrelated playable row with the same destination ID.
  static Map<String, MusicTrack> _sessionTrackCatalog(
    List<MusicTrack> tracks,
    Map<String, RestoredTrackReference> references,
  ) {
    for (final entry in references.entries) {
      entry.value.validate();
      if (entry.key != entry.value.mappedId) {
        throw const FormatException('恢复歌曲引用的目标身份不一致');
      }
    }
    final byId = <String, MusicTrack>{};
    for (final track in tracks) {
      if (track.isTemporary) continue;
      if (byId.containsKey(track.id)) {
        throw StateError('待恢复曲库包含重复身份');
      }
      byId[track.id] = track;
    }
    for (final entry in references.entries) {
      final reference = entry.value;
      final track = byId[entry.key];
      if (track == null) {
        byId[entry.key] = MusicTrack(
          id: entry.key,
          sourceId: '',
          sourceType: MusicSourceType.unresolved,
          title: '来源缺失',
          restoredFrom: reference.knownOrigin,
        );
        continue;
      }
      final origin = track.restoredFrom;
      if (track.sourceType != MusicSourceType.unresolved ||
          origin == null ||
          track.localIdentityPinned) {
        throw const FormatException('恢复歌曲引用与已有曲目冲突');
      }
      // mergedWith checks namespace, original identity and known source type;
      // a later pinned-identity hint is additional knowledge, not a conflict.
      reference.mergedWith(
        RestoredTrackReference(
          libraryId: origin.libraryId,
          trackId: origin.trackId,
          knownOrigin: origin,
        ),
      );
    }
    return byId;
  }

  Future<void> _persistSession({
    bool throttled = false,
    bool requireConfirmation = false,
  }) {
    if (!_lifecycle.canPersist) return _pendingPersistence;
    if (_relocationPersistenceSuspended) return _pendingPersistence;
    final prefs = _preferences;
    if (prefs == null) return Future.value();
    final now = DateTime.now();
    if (throttled && now.difference(_lastSessionSave).inSeconds < 5) {
      return _pendingPersistence;
    }
    _lastSessionSave = now;
    final durableIndices = [
      for (var index = 0; index < _queue.length; index++)
        if (!_queue[index].isTemporary) index,
    ];
    final durableQueue = [for (final index in durableIndices) _queue[index]];
    final selectedIsDurable = currentTrack?.isTemporary == false;
    final durableIndex = selectedIsDurable
        ? durableIndices.indexOf(_queueIndex)
        : 0;
    final durableIds = durableQueue.map((track) => track.id).toSet();
    final snapshot = currentTrack == null || durableQueue.isEmpty
        ? null
        : PlaybackSessionSnapshot(
            queueIds: durableQueue.map((track) => track.id).toList(),
            currentIndex: durableIndex < 0 ? 0 : durableIndex,
            position: !selectedIsDurable || status == PlaybackStatus.completed
                ? Duration.zero
                : position,
            nextUpIds: _nextUp.where(durableIds.contains).toList(),
            shuffle: selectedIsDurable ? _sessionShuffle(durableIds) : null,
          );
    final saving = _pendingPersistence.then(
      (_) => prefs.setPlaybackSession(snapshot),
    );
    _pendingPersistence = saving.catchError((Object error) {
      debugPrint('播放会话保存失败：${error.runtimeType}');
    });
    return requireConfirmation ? saving : _pendingPersistence;
  }

  PlaybackShuffleSnapshot? _sessionShuffle(Set<String> durableIds) {
    if (!_mode.isShuffle ||
        _shuffleCursor < 0 ||
        _shuffleCursor >= _shuffleHistory.length ||
        _shuffleHistory[_shuffleCursor] != currentTrack?.id) {
      return null;
    }
    final retained = _shuffleHistory.where(durableIds.contains).toList();
    final cursor =
        _shuffleHistory
            .take(_shuffleCursor + 1)
            .where(durableIds.contains)
            .length -
        1;
    // Retain the current point and its forward history, while bounding durable
    // data during long shuffle sessions spanning many completed cycles.
    final end = min(
      retained.length,
      max(PlaybackShuffleSnapshot.maxHistory, cursor + 1),
    );
    final start = max(0, end - PlaybackShuffleSnapshot.maxHistory);
    return PlaybackShuffleSnapshot(
      historyIds: retained.sublist(start, end),
      cursor: cursor - start,
      remainingIds: _shuffleRemaining
          .where((id) => durableIds.contains(id) && id != currentTrack?.id)
          .toSet()
          .toList(),
    );
  }

  Future<void> flushSession({bool requireConfirmation = false}) =>
      _runSelectionCommand(
        () => _flushSessionCommand(requireConfirmation: requireConfirmation),
      );

  Future<void> _flushSessionCommand({required bool requireConfirmation}) async {
    _saveCurrentHistory();
    await Future.wait([
      _persistSession(requireConfirmation: requireConfirmation),
      _pendingHistory,
    ]);
    if (requireConfirmation && _historyPersistenceFailures.isNotEmpty) {
      final failure = _historyPersistenceFailures.values.first;
      Error.throwWithStackTrace(failure.error, failure.stack);
    }
  }

  /// Refresh library tags without reloading media or changing queue identities.
  void updateLibraryTracks(List<MusicTrack> tracks) {
    final snapshot = List<MusicTrack>.of(tracks);
    _runSynchronousSelectionCommand(
      () => _updateLibraryTracksCommand(snapshot),
    );
  }

  /// Publishes committed media identity migrations into the live queue and its
  /// durable snapshot without starting playback or changing queue occurrences.
  Future<void> applyRestoredTrackRelinks(Map<String, MusicTrack> replacements) {
    final frozen = Map<String, MusicTrack>.unmodifiable(replacements);
    return _runSelectionCommand(() async {
      final migrations = <String, MusicTrack>{};
      for (final entry in frozen.entries) {
        if (entry.key == entry.value.id || entry.value.needsRelink) {
          throw ArgumentError('媒体重新关联目标无效');
        }
        if (_queue.any((track) => track.id == entry.key)) {
          migrations[entry.key] = entry.value;
        }
      }
      if (migrations.isEmpty) return;
      if (currentTrack != null &&
          migrations.containsKey(currentTrack!.id) &&
          _state.status == PlaybackStatus.playing) {
        throw StateError('当前曲目仍在播放，请先暂停后重试');
      }

      await _pendingHistory;
      await _invalidateSuccessor(queueChanged: true);
      _queue = [for (final track in _queue) migrations[track.id] ?? track];
      String remap(String id) => migrations[id]?.id ?? id;
      final current = currentTrack;
      final previousNextUp = List<String>.of(_nextUp);
      _nextUp
        ..clear()
        ..addAll(<String>{for (final id in previousNextUp) remap(id)});
      final previousHistory = List<String>.of(_shuffleHistory);
      final previousRemaining = List<String>.of(_shuffleRemaining);
      _shuffleHistory
        ..clear()
        ..addAll(previousHistory.map(remap));
      _shuffleRemaining
        ..clear()
        ..addAll(previousRemaining.map(remap).toSet());
      _restoredTrackReferences = {
        for (final entry in _restoredTrackReferences.entries)
          if (!migrations.containsKey(entry.key)) entry.key: entry.value,
      };
      for (final oldId in migrations.keys) {
        _historyGenerations.remove(oldId);
        _historyWriteVersions.remove(oldId);
        _removedHistoryIds.remove(oldId);
      }
      if (current != null) {
        _wantPlaying = false;
        _selectionNeedsLoad = true;
        _state = _state.copyWith(
          status: PlaybackStatus.paused,
          trackId: current.id,
          duration: current.duration,
          clearDuration: current.duration == null,
          clearErrorMessage: true,
          clearOccurrenceToken: true,
        );
        _loadLyricsForTrack(current);
        _updateActiveLyric(position);
      }
      await _publishMediaQueue(track: current);
      await _persistSession(requireConfirmation: true);
      if (!_disposed) notifyListeners();
    });
  }

  void _updateLibraryTracksCommand(List<MusicTrack> tracks) {
    if (_disposed || _queue.isEmpty) return;
    final byId = _sessionTrackCatalog([
      for (final track in tracks) _currentLocalSource(track),
    ], _restoredTrackReferences);
    final sourceChanged = _queue.any((track) {
      final replacement = byId[track.id];
      return replacement != null && !_sameSourceVersion(track, replacement);
    });
    if (sourceChanged) {
      // Stable IDs survive rescans and cloud synchronization. A prepared native
      // entry still refers to its old file/version, so revoke it before
      // publishing replacement metadata or accepting a late resolution.
      unawaited(_invalidateSuccessor(queueChanged: true));
    }
    final old = currentTrack;
    _queue = [
      for (final track in _queue)
        track.isTemporary ? track : byId[track.id] ?? track,
    ];
    final selected = currentTrack;
    if (selected != null) {
      if (selected.lyrics != old?.lyrics) {
        _loadLyricsForTrack(selected);
        _updateActiveLyric(position);
      }
      if ((_state.duration == null || _state.duration == Duration.zero) &&
          selected.duration != null) {
        _state = _state.copyWith(duration: selected.duration);
      }
    }
    unawaited(_publishMediaQueue());
    notifyListeners();
    if (sourceChanged) _maybePrepareSuccessor();
  }

  static bool _sameSourceVersion(MusicTrack before, MusicTrack after) =>
      before.sourceType == after.sourceType &&
      before.sourceId == after.sourceId &&
      before.filePath == after.filePath &&
      before.pickCode == after.pickCode &&
      before.sha1 == after.sha1 &&
      before.fileSize == after.fileSize &&
      before.modifiedAt == after.modifiedAt &&
      before.fileModifiedMicros == after.fileModifiedMicros;

  /// Pauses at a deadline or when the current track finishes; never quits app.
  void setSleepTimer({Duration? after, bool afterCurrentTrack = false}) =>
      _runSynchronousSelectionCommand(
        () => _setSleepTimerCommand(
          after: after,
          afterCurrentTrack: afterCurrentTrack,
        ),
      );

  void _setSleepTimerCommand({
    Duration? after,
    bool afterCurrentTrack = false,
  }) {
    unawaited(_invalidateSuccessor());
    _sleepTimer?.cancel();
    _sleepDeadline = null;
    if (_retirementAdmission) {
      _sleepAfterTrack = false;
      return;
    }
    _sleepAfterTrack = afterCurrentTrack;
    if (after != null && after > Duration.zero && !afterCurrentTrack) {
      _sleepDeadline = DateTime.now().add(after);
      _sleepTimer = Timer(after, () {
        _sleepDeadline = null;
        if (!_disposed && !_retirementAdmission && _lifecycle.isActive) {
          unawaited(_runSelectionCommand(_pauseCommand));
          notifyListeners();
        }
      });
    }
    if (!_disposed) notifyListeners();
    _maybePrepareSuccessor();
  }

  void _resetShuffle() {
    _shuffleHistory.clear();
    _shuffleCursor = -1;
    _shuffleRemaining
      ..clear()
      ..addAll(_queue.map((track) => track.id).toSet());
  }

  void _rememberShuffle(String id) {
    if (!_mode.isShuffle) return;
    if (_shuffleCursor >= 0 && _shuffleHistory[_shuffleCursor] == id) return;
    _shuffleHistory.removeRange(_shuffleCursor + 1, _shuffleHistory.length);
    _shuffleHistory.add(id);
    _shuffleCursor = _shuffleHistory.length - 1;
    _shuffleRemaining.remove(id);
  }

  /// Replaces the playback queue and begins playing [startIndex].
  Future<void> playQueue(
    List<MusicTrack> tracks, {
    int startIndex = 0,
    bool resumeLastPosition = false,
  }) {
    final snapshot = List<MusicTrack>.of(tracks);
    return _runSelectionCommand(
      () => _playQueueCommand(
        snapshot,
        startIndex: startIndex,
        resumeLastPosition: resumeLastPosition,
      ),
    );
  }

  Future<void> _playQueueCommand(
    List<MusicTrack> tracks, {
    int startIndex = 0,
    bool resumeLastPosition = false,
  }) async {
    if (tracks.isEmpty) return;
    if (_disposed) return;
    _saveCurrentHistory();
    unawaited(_invalidateSuccessor(queueChanged: true));
    _queue = tracks.map(_currentLocalSource).toList();
    _nextUp.clear();
    _resetShuffle();
    final safeIndex = startIndex.clamp(0, _queue.length - 1);
    await _playIndex(safeIndex, resumeLastPosition: resumeLastPosition);
  }

  /// Plays [track], optionally within [contextQueue].
  Future<void> playTrack(MusicTrack track, {List<MusicTrack>? contextQueue}) {
    final snapshot = contextQueue == null
        ? null
        : List<MusicTrack>.of(contextQueue);
    return _runSelectionCommand(
      () => _playTrackCommand(track, contextQueue: snapshot),
    );
  }

  Future<void> _playTrackCommand(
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
    await _playQueueCommand(sourceQueue, startIndex: index);
  }

  Future<void> playQueueIndex(int index) =>
      _runSelectionCommand(() => _playQueueIndexCommand(index));

  Future<void> _playQueueIndexCommand(int index) async {
    if (index < 0 || index >= _queue.length) return;
    await _playIndex(index);
  }

  void addToQueue(MusicTrack track) {
    addTracksToQueue([track]);
  }

  /// Append a selection once, preserving its order and publishing one snapshot.
  void addTracksToQueue(Iterable<MusicTrack> tracks) {
    final snapshot = List<MusicTrack>.of(tracks);
    _runSynchronousSelectionCommand(() => _addTracksToQueueCommand(snapshot));
  }

  void _addTracksToQueueCommand(Iterable<MusicTrack> tracks) {
    if (_disposed) return;
    final knownIds = _queue.map((track) => track.id).toSet();
    final added = [
      for (final track in tracks)
        if (knownIds.add(track.id)) _currentLocalSource(track),
    ];
    if (added.isEmpty) return;
    unawaited(_invalidateSuccessor(queueChanged: true));
    _queue = [..._queue, ...added];
    _ensureQueueSelection();
    final remainingIds = _shuffleRemaining.toSet();
    for (final track in added) {
      _removedHistoryIds.remove(track.id);
      if (currentTrack?.id != track.id && remainingIds.add(track.id)) {
        _shuffleRemaining.add(track.id);
      }
    }
    unawaited(_persistSession());
    unawaited(_publishMediaQueue());
    notifyListeners();
  }

  void _ensureQueueSelection() {
    if (currentTrack != null || _queue.isEmpty) return;
    _queueIndex = 0;
    _selectionNeedsLoad = true;
    _playbackFailure = null;
    final track = currentTrack!;
    _state = PlaybackState(
      status: PlaybackStatus.paused,
      trackId: track.id,
      duration: track.duration,
    );
    _loadLyricsForTrack(track);
    _rememberShuffle(track.id);
  }

  /// Moves an existing entry (or inserts a new track) immediately after current.
  void playNext(MusicTrack track) =>
      _runSynchronousSelectionCommand(() => _playNextCommand(track));

  void _playNextCommand(MusicTrack track) {
    if (_disposed || currentTrack?.id == track.id) return;
    _removedHistoryIds.remove(track.id);
    unawaited(_invalidateSuccessor(queueChanged: true));
    final currentId = currentTrack?.id;
    final updated = _queue.where((item) => item.id != track.id).toList();
    _queueIndex = currentId == null
        ? -1
        : updated.indexWhere((item) => item.id == currentId);
    updated.insert(
      (_queueIndex + 1).clamp(0, updated.length),
      _currentLocalSource(track),
    );
    _queue = updated;
    _ensureQueueSelection();
    _nextUp.remove(track.id);
    _nextUp.insert(0, track.id);
    _shuffleRemaining.remove(track.id);
    _shuffleRemaining.insert(0, track.id);
    unawaited(_publishMediaQueue());
    unawaited(_persistSession());
    notifyListeners();
  }

  /// Uses ReorderableListView's insertion-index convention.
  void reorderQueue(int oldIndex, int newIndex) =>
      _runSynchronousSelectionCommand(
        () => _reorderQueueCommand(oldIndex, newIndex),
      );

  void _reorderQueueCommand(int oldIndex, int newIndex) {
    if (_disposed ||
        oldIndex < 0 ||
        oldIndex >= _queue.length ||
        newIndex < 0 ||
        newIndex > _queue.length) {
      return;
    }
    unawaited(_invalidateSuccessor(queueChanged: true));
    final selected = currentTrack;
    if (newIndex > oldIndex) newIndex--;
    final updated = List<MusicTrack>.from(_queue);
    updated.insert(newIndex, updated.removeAt(oldIndex));
    _queue = updated;
    if (selected != null) _queueIndex = updated.indexOf(selected);
    unawaited(_publishMediaQueue());
    unawaited(_persistSession());
    notifyListeners();
  }

  Future<void> removeFromQueue(int index) =>
      _runSelectionCommand(() => _removeFromQueueCommand(index));

  Future<void> _removeFromQueueCommand(int index) async {
    if (index < 0 || index >= _queue.length) return;
    unawaited(_invalidateSuccessor(queueChanged: true));
    final removingCurrent = index == _queueIndex;
    if (removingCurrent) _saveCurrentHistory();
    final continuePlaying = _wantPlaying;
    final updated = List<MusicTrack>.from(_queue)..removeAt(index);
    _queue = updated;
    _shuffleRemaining.removeWhere(
      (id) => !_queue.any((track) => track.id == id),
    );
    if (updated.isEmpty) {
      _queueIndex = -1;
      await _stopCommand();
      return;
    }

    if (removingCurrent) {
      final nextIndex = index.clamp(0, updated.length - 1);
      await _playIndex(nextIndex, autoplay: continuePlaying);
    } else if (index < _queueIndex) {
      _queueIndex--;
      await _publishMediaQueue();
      if (_disposed) return;
      notifyListeners();
    } else {
      await _publishMediaQueue();
      if (_disposed) return;
      notifyListeners();
    }
    await _persistSession();
  }

  /// Removes a committed library selection in one synchronous queue edit.
  /// Default history suppression is necessary when the caller already removed
  /// the database rows; old queued writes/tail events must not revive them.
  Future<void> removeTracksFromQueue(
    Iterable<String> ids, {
    bool recordHistory = false,
  }) {
    final snapshot = Set<String>.of(ids);
    return _runSelectionCommand(
      () =>
          _removeTracksFromQueueCommand(snapshot, recordHistory: recordHistory),
    );
  }

  Future<void> _removeTracksFromQueueCommand(
    Iterable<String> ids, {
    bool recordHistory = false,
  }) async {
    if (_disposed) return;
    final removedIds = Set<String>.of(ids);
    if (removedIds.isEmpty) return;
    if (!recordHistory) {
      for (final id in removedIds) {
        _removedHistoryIds.add(id);
        _historyWriteVersions.update(
          id,
          (value) => value + 1,
          ifAbsent: () => 1,
        );
        _historyGenerations.remove(id);
      }
      _outgoingHistory.removeWhere(
        (_, value) => removedIds.contains(value.track.id),
      );
    }
    if (!_queue.any((track) => removedIds.contains(track.id))) {
      if (!recordHistory) await _pendingHistory;
      return;
    }

    // Native cancellation can synchronously reconcile a boundary already
    // crossed by the engine. Capture the actual current selection afterwards.
    final cancellation = _invalidateSuccessor(queueChanged: true);
    final oldQueue = _queue;
    final oldIndex = _queueIndex;
    final removingCurrent =
        currentTrack != null && removedIds.contains(currentTrack!.id);
    final continuePlaying = _wantPlaying;
    if (recordHistory && removingCurrent) _saveCurrentHistory();
    final retainedIndices = <int>[
      for (var index = 0; index < oldQueue.length; index++)
        if (!removedIds.contains(oldQueue[index].id)) index,
    ];
    _queue = [for (final index in retainedIndices) oldQueue[index]];
    final retainedIds = _queue.map((track) => track.id).toSet();
    _nextUp.removeWhere((id) => !retainedIds.contains(id));
    _shuffleRemaining.removeWhere((id) => !retainedIds.contains(id));
    final retainedHistoryCursor = _shuffleHistory
        .take(_shuffleCursor + 1)
        .where(retainedIds.contains)
        .length;
    _shuffleHistory.removeWhere((id) => !retainedIds.contains(id));
    _shuffleCursor = retainedHistoryCursor - 1;

    if (_queue.isEmpty) {
      _queueIndex = -1;
      await _stopCommand();
    } else if (removingCurrent) {
      final following = retainedIndices.indexWhere((index) => index > oldIndex);
      final nextIndex = following < 0 ? retainedIndices.length - 1 : following;
      // _playIndex normally flushes the previous current history. The deleted
      // selection has already been handled above; do not alias it to a survivor.
      _queueIndex = -1;
      await _playIndex(nextIndex, autoplay: continuePlaying);
    } else {
      _queueIndex = retainedIndices.indexOf(oldIndex);
      _ensureQueueSelection();
      final request = _requestGeneration;
      final revision = _queueRevision;
      await cancellation;
      if (_disposed ||
          request != _requestGeneration ||
          revision != _queueRevision) {
        return;
      }
      await _publishMediaQueue();
      if (_disposed ||
          request != _requestGeneration ||
          revision != _queueRevision) {
        return;
      }
      await _persistSession();
      if (_disposed ||
          request != _requestGeneration ||
          revision != _queueRevision) {
        return;
      }
      notifyListeners();
      _maybePrepareSuccessor();
    }
    if (!recordHistory) await _pendingHistory;
  }

  Future<void> clearQueue() => _runSelectionCommand(_clearQueueCommand);

  Future<void> _clearQueueCommand() async {
    _saveCurrentHistory();
    unawaited(_invalidateSuccessor(queueChanged: true));
    _queue = const [];
    _queueIndex = -1;
    _nextUp.clear();
    _resetShuffle();
    await _stopCommand();
  }

  Future<void> togglePlayPause() =>
      _runSelectionCommand(_togglePlayPauseCommand);

  Future<void> _togglePlayPauseCommand() async {
    if (isPlaying ||
        (_state.status == PlaybackStatus.loading && _wantPlaying)) {
      await _pauseCommand();
    } else {
      await _playCommand();
    }
  }

  /// Idempotent play command for system controls, which must never toggle pause.
  Future<void> play() => _runSelectionCommand(_playCommand);

  Future<void> _playCommand() async {
    if (_disposed || currentTrack == null || isPlaying) return;
    if (_loadingGeneration != null) {
      _wantPlaying = true;
      _state = _state.copyWith(status: PlaybackStatus.loading);
      await _publishMediaState();
      if (!_disposed) notifyListeners();
      return;
    }
    if (_selectionNeedsLoad ||
        _state.status == PlaybackStatus.error ||
        _state.status == PlaybackStatus.idle ||
        _state.status == PlaybackStatus.completed) {
      await _playIndex(
        _queueIndex,
        // Ordinary reloads (including restored cloud queues) retain offline
        // preference. Only retrying a failed source must bypass cached URLs.
        forceRefreshCloudUrl:
            _state.status == PlaybackStatus.error &&
            (_playbackFailure?.refreshCloudSource ?? false),
        explicitPosition:
            _selectionNeedsLoad || _state.status == PlaybackStatus.error
            ? position
            : null,
        recovering:
            _state.status == PlaybackStatus.error &&
            _historyCountedGeneration == _requestGeneration,
      );
    } else {
      _wantPlaying = true;
      // Source resolution/load may still be in flight after a loading pause.
      if (_state.status != PlaybackStatus.loading) {
        final generation = _requestGeneration;
        try {
          await _engine.play();
        } catch (error) {
          if (_disposed || generation != _requestGeneration) return;
          _wantPlaying = false;
          _playbackFailure = _classifyFailure(error);
          // Resume errors (for example unconfirmed DSP or audio focus) do not
          // invalidate an already opened source or its precise media position.
          _state = _state.copyWith(
            status: PlaybackStatus.paused,
            errorMessage: _playbackFailure!.message,
          );
          await _publishMediaState();
          if (!_disposed) notifyListeners();
        }
      }
    }
  }

  Future<void> pause() => _runSelectionCommand(_pauseCommand);

  Future<void> _pauseCommand() async {
    if (_disposed) return;
    _wantPlaying = false;
    final cancelSuccessor = _invalidateSuccessor();
    final generation = _requestGeneration;
    if (_selectionNeedsLoad) {
      await _persistSession();
      return;
    }
    // Track an issued pause just like source replacement does: a newer load
    // must wait for it, while a pause still waiting to run must not touch the
    // newer selection. Native cleanup may be delayed behind a pending append.
    final sourcePause = _pendingSourcePause.then((_) async {
      if (_disposed || generation != _requestGeneration || _wantPlaying) return;
      await _engine.pause();
    });
    _pendingSourcePause = sourcePause.catchError((Object _) {});
    await Future.wait([cancelSuccessor, sourcePause]);
    if (_disposed || generation != _requestGeneration || _wantPlaying) return;
    // Resolving a cloud URL can take time before the engine has a track to emit.
    if (_state.status == PlaybackStatus.loading) {
      _state = _state.copyWith(status: PlaybackStatus.paused);
      await _publishMediaState();
      if (!_disposed) notifyListeners();
    }
    _saveCurrentHistory();
    await _persistSession();
  }

  Future<void> seek(Duration position) =>
      _runSelectionCommand(() => _seekCommand(position));

  Future<void> _seekCommand(Duration position) async {
    if (currentTrack == null) return;
    final cancelSuccessor = _invalidateSuccessor();
    final maxDuration = duration;
    var target = position;
    if (target < Duration.zero) target = Duration.zero;
    if (maxDuration > Duration.zero && target > maxDuration) {
      target = maxDuration;
    }
    if (_selectionNeedsLoad) {
      _state = _state.copyWith(position: target);
    } else {
      final generation = _requestGeneration;
      await cancelSuccessor;
      if (_disposed || generation != _requestGeneration) return;
      await _engine.seek(target);
      if (_disposed || generation != _requestGeneration) return;
      _state = _state.copyWith(position: target);
    }
    _updateActiveLyric(target);
    _saveCurrentHistory();
    await _persistSession();
    await _publishMediaState();
    if (!_disposed) notifyListeners();
    _maybePrepareSuccessor();
  }

  Future<void> next({bool autoAdvance = false}) =>
      _runSelectionCommand(() => _nextCommand(autoAdvance: autoAdvance));

  Future<void> _nextCommand({bool autoAdvance = false}) async {
    if (_queue.isEmpty) return;
    final selection = autoAdvance
        ? _nextSelection ?? _selectSuccessor(autoAdvance: true)
        : _mode.repeatsOne
        ? _selectSuccessor(autoAdvance: false)
        : _nextSelection ?? _selectSuccessor(autoAdvance: false);
    if (selection == null) {
      _wantPlaying = false;
      notifyListeners();
      return;
    }
    _commitSuccessorSelection(selection);
    await _playIndex(
      selection.index,
      rememberShuffle: selection.rememberShuffle,
    );
  }

  Future<void> previous() => _runSelectionCommand(_previousCommand);

  Future<void> _previousCommand() async {
    if (_queue.isEmpty) return;
    if (position.inSeconds > 3) {
      await _seekCommand(Duration.zero);
      return;
    }
    if (_mode.isShuffle && _queue.length > 1) {
      while (_shuffleCursor > 0) {
        final id = _shuffleHistory[--_shuffleCursor];
        final index = _queue.indexWhere((track) => track.id == id);
        if (index >= 0) {
          await _playIndex(index, rememberShuffle: false);
          return;
        }
      }
      await _seekCommand(Duration.zero);
      return;
    }
    if (_queueIndex > 0) {
      await _playIndex(_queueIndex - 1);
    } else if (!_mode.isShuffle && _mode.repeatsAll) {
      await _playIndex(_queue.length - 1);
    } else {
      await _seekCommand(Duration.zero);
    }
  }

  Future<void> stop() => _runSelectionCommand(_stopCommand);

  Future<void> _stopCommand() async {
    if (_disposed) return;
    _saveCurrentHistory();
    final cancelSuccessor = _invalidateSuccessor(resetSelection: true);
    final generation = ++_requestGeneration;
    _loadingGeneration = null;
    _wantPlaying = false;
    _lyrics = ParsedLyrics.empty;
    _activeLyricIndex = -1;
    _selectionNeedsLoad = false;
    _playbackFailure = null;
    await cancelSuccessor;
    if (_disposed || generation != _requestGeneration) return;
    await _engine.stop();
    if (_disposed || generation != _requestGeneration) return;
    _state = const PlaybackState(status: PlaybackStatus.idle);
    await _publishMediaQueue(clearMetadata: true);
    if (_disposed || generation != _requestGeneration) return;
    await _persistSession();
    notifyListeners();
  }

  Future<void> setVolume(double value) =>
      _acceptOperation(() => _setVolumeCommand(value));

  Future<void> _setVolumeCommand(double value) async {
    if (!value.isFinite) throw ArgumentError.value(value, 'value');
    final target = value.clamp(0.0, 1.0);
    final unmute = target > 0 && _muted;
    try {
      if (unmute) {
        await _engine.setMuted(false);
        _muted = false;
      }
      await _engine.setVolume(target);
      _volume = target;
    } finally {
      // A partial native change (unmute followed by a rejected volume) is
      // still real. Storage failure must never suppress its UI notification.
      await _publishMediaSettings();
      notifyListeners();
    }
    // Also save a confirmed unmute from an earlier partially failed command.
    await _saveAudioLevels(volume: target, muted: _muted);
  }

  Future<void> _saveAudioLevels({double? volume, bool? muted}) async {
    if (!_lifecycle.canPersist) return;
    var failed = false;
    if (muted != null) {
      try {
        await _preferences?.setMuted(muted);
      } catch (_) {
        failed = true;
      }
    }
    if (volume != null) {
      try {
        await _preferences?.setVolume(volume);
      } catch (_) {
        failed = true;
      }
    }
    if (failed) throw const PlaybackAudioSettingsSaveException();
  }

  /// Saving again must not replay toggleMute or alter the audible state.
  Future<void> retryAudioSettingsSave() {
    return _acceptOperation(
      () => _saveAudioLevels(volume: _volume, muted: _muted),
    );
  }

  /// Serializes native mutations and folds rapid selections into the latest.
  /// The visible rate is always the engine-confirmed value, never the intent.
  Future<void> setPlaybackRate(double value) {
    if (_localSourceRelocation != null) {
      return _runSelectionCommand(() => _setPlaybackRateCommand(value));
    }
    return _acceptOperation(() => _setPlaybackRateCommand(value));
  }

  Future<void> _setPlaybackRateCommand(double value, {bool persist = true}) {
    PlaybackRates.validate(value);
    if (_disposed) return Future.error(StateError('播放器已关闭'));
    if (!supportsPlaybackRate) {
      return Future.error(UnsupportedError('当前播放引擎不支持倍速'));
    }
    _playbackRateRequestVersion++;
    _requestedPlaybackRate = (rate: value, persist: persist);
    final pending = _playbackRateOperation;
    if (pending != null) return pending;
    final completion = Completer<void>();
    _playbackRateOperation = completion.future;
    _playbackRateError = null;
    notifyListeners();
    unawaited(_drainPlaybackRate(completion));
    return completion.future;
  }

  Future<void> _drainPlaybackRate(Completer<void> completion) async {
    final control = _engine as PlaybackRateControl;
    Object? failure;
    StackTrace? failureStack;
    while (_requestedPlaybackRate != null && !_disposed) {
      final request = _requestedPlaybackRate!;
      final target = request.rate;
      _requestedPlaybackRate = null;
      try {
        await control.setPlaybackRate(target);
        _playbackRate = PlaybackRates.validate(control.playbackRate);
        _state = _state.copyWith(playbackRate: _playbackRate);
        if ((_playbackRate - target).abs() > 0.00001) {
          throw StateError('播放引擎未确认倍速');
        }
        await _publishMediaState();
        // A superseded intermediate value need not hit persistent storage.
        if (request.persist &&
            _lifecycle.canPersist &&
            _requestedPlaybackRate == null) {
          await _preferences?.setPlaybackRate(_playbackRate);
        }
        failure = null;
        _playbackRateError = null;
      } catch (error, stack) {
        final actual = control.playbackRate;
        if (actual.isFinite &&
            actual >= PlaybackRates.minimum &&
            actual <= PlaybackRates.maximum) {
          _playbackRate = actual;
          _state = _state.copyWith(playbackRate: actual);
          await _publishMediaState();
        }
        failure = error;
        failureStack = stack;
        _playbackRateError = '倍速设置或保存失败，请重试';
      }
      if (!_disposed) notifyListeners();
    }
    _playbackRateOperation = null;
    if (!_disposed) notifyListeners();
    if (failure == null) {
      completion.complete();
    } else {
      completion.completeError(failure, failureStack);
    }
  }

  Future<void> toggleMute() => _acceptOperation(_toggleMuteCommand);

  Future<void> _toggleMuteCommand() async {
    final target = !_muted;
    await _engine.setMuted(target);
    _muted = target;
    await _publishMediaSettings();
    notifyListeners();
    await _saveAudioLevels(muted: target);
  }

  Future<void> cyclePlaybackMode() =>
      _runSelectionCommand(_cyclePlaybackModeCommand);

  Future<void> _cyclePlaybackModeCommand() async {
    const values = [
      PlaybackMode.sequence,
      PlaybackMode.repeatAll,
      PlaybackMode.repeatOne,
      PlaybackMode.shuffle,
    ];
    final current = _mode.isShuffle ? PlaybackMode.shuffle : _mode;
    await _setPlaybackModeCommand(
      values[(values.indexOf(current) + 1) % values.length],
    );
  }

  Future<void> setSystemLoopMode(SystemMediaLoopMode mode) =>
      _runSelectionCommand(
        () => _setPlaybackModeCommand(
          _mode.isShuffle
              ? switch (mode) {
                  SystemMediaLoopMode.none => PlaybackMode.shuffleOnce,
                  SystemMediaLoopMode.track => PlaybackMode.shuffleRepeatOne,
                  SystemMediaLoopMode.playlist => PlaybackMode.shuffle,
                }
              : switch (mode) {
                  SystemMediaLoopMode.none => PlaybackMode.sequence,
                  SystemMediaLoopMode.track => PlaybackMode.repeatOne,
                  SystemMediaLoopMode.playlist => PlaybackMode.repeatAll,
                },
        ),
      );

  Future<void> setSystemShuffle(bool enabled) => _runSelectionCommand(
    () => _setPlaybackModeCommand(
      enabled
          ? switch (_mode.loopMode) {
              SystemMediaLoopMode.none => PlaybackMode.shuffleOnce,
              SystemMediaLoopMode.track => PlaybackMode.shuffleRepeatOne,
              SystemMediaLoopMode.playlist => PlaybackMode.shuffle,
            }
          : switch (_mode.loopMode) {
              SystemMediaLoopMode.none => PlaybackMode.sequence,
              SystemMediaLoopMode.track => PlaybackMode.repeatOne,
              SystemMediaLoopMode.playlist => PlaybackMode.repeatAll,
            },
    ),
  );

  Future<void> _setPlaybackModeCommand(PlaybackMode target) async {
    if (target != _mode) {
      await _invalidateSuccessor(queueChanged: true);
      final preserveShuffle = _mode.isShuffle && target.isShuffle;
      _mode = target;
      if (!preserveShuffle) {
        _resetShuffle();
        if (currentTrack != null) _rememberShuffle(currentTrack!.id);
      }
    }
    try {
      if (_lifecycle.canPersist) {
        await _preferences?.setPlaybackMode(_mode.name);
      }
    } finally {
      // The runtime mode has already changed. A rejected settings write must
      // not leave its session, media controls or visible state at the old mode.
      await _persistSession();
      await _publishMediaState();
      notifyListeners();
      _maybePrepareSuccessor();
    }
  }

  Future<void> setAudioDevice(String deviceId) {
    if (_localSourceRelocation != null) {
      return _runSelectionCommand(
        () => _setAudioDevice(deviceId, persist: true),
      );
    }
    return _acceptOperation(() => _setAudioDevice(deviceId, persist: true));
  }

  Future<void> retryAudioDevice() {
    if (!_lifecycle.isActive || _retirementAdmission) {
      return Future.error(StateError('播放器运行图尚未激活或正在关闭'));
    }
    if (_disposed || _closeRequested) {
      return Future.error(StateError('播放器已关闭'));
    }
    final requested = _lastRequestedAudioDevice;
    if (requested == null) return Future.value();
    if (_localSourceRelocation != null) {
      return _runSelectionCommand(
        () => _setAudioDevice(requested, persist: true),
      );
    }
    return _acceptOperation(() => _setAudioDevice(requested, persist: true));
  }

  /// Serializes native changes and replaces selections not yet started. The
  /// selected ID is never an optimistic request or an unconfirmed saved value.
  Future<void> _setAudioDevice(String deviceId, {required bool persist}) {
    if (_disposed) return Future.error(StateError('播放器已关闭'));
    final id = deviceId.trim();
    _audioDeviceRequestVersion++;
    _lastRequestedAudioDevice = id;
    _requestedAudioDevice = (id: id, persist: persist);
    final pending = _audioDeviceOperation;
    if (pending != null) return pending;
    final completion = Completer<void>();
    _audioDeviceOperation = completion.future;
    _audioDeviceError = null;
    notifyListeners();
    unawaited(_drainAudioDevice(completion));
    return completion.future;
  }

  Future<void> _drainAudioDevice(Completer<void> completion) async {
    Object? failure;
    StackTrace? failureStack;
    while (_requestedAudioDevice != null && !_disposed) {
      final request = _requestedAudioDevice!;
      _requestedAudioDevice = null;
      var applied = false;
      try {
        await _invalidateSuccessor(throwOnFailure: true);
        if (_disposed) throw StateError('播放器已关闭');
        final devices = await _engine.listAudioDevices();
        if (_disposed) throw StateError('播放器已关闭');
        if (devices.isNotEmpty) {
          _audioDevices = devices;
          _audioDevicesError = null;
        }
        // Native adapters use "auto"; legacy adapters can explicitly expose
        // the empty ID as their system-default entry.
        final id =
            request.id.isEmpty && devices.any((device) => device.id == 'auto')
            ? 'auto'
            : request.id;
        if (!devices.any((device) => device.id == id)) {
          throw StateError('请求的音频输出设备不可用');
        }
        await _engine.setAudioDevice(id);
        _selectedAudioDevice = id;
        applied = true;
        // A newer queued choice will own the durable setting. Do not persist
        // a superseded intermediate device while the native queue catches up.
        // During close, queued requests are cancelled, so save the device the
        // accepted native mutation actually confirmed instead.
        if (request.persist &&
            _lifecycle.canPersist &&
            (_requestedAudioDevice == null || _disposed)) {
          await _preferences?.setAudioOutputDevice(id);
        }
        failure = null;
        _audioDeviceError = null;
      } catch (error, stack) {
        failure = error;
        failureStack = stack;
        _audioDeviceError = applied
            ? '音频输出已切换，但未能保存设置，请重试'
            : '音频输出设备未能切换，请确认设备可用后重试';
      }
      if (!_disposed) notifyListeners();
    }
    if (_requestedAudioDevice != null) {
      _requestedAudioDevice = null;
      failure = StateError('播放器已关闭');
      failureStack = StackTrace.current;
    }
    _audioDeviceOperation = null;
    if (!_disposed) {
      notifyListeners();
      _maybePrepareSuccessor();
    }
    if (failure == null) {
      completion.complete();
    } else {
      completion.completeError(failure, failureStack);
    }
  }

  /// Keeps the next-up/shuffle choice while replacing its native permission.
  /// Gate preparation synchronously, including while earlier settings changes
  /// drain, so position events cannot prepare an intermediate strategy.
  Future<void> setCrossfadeSettings(CrossfadeSettings settings) {
    if (_localSourceRelocation != null) {
      return _runSelectionCommand(() => _setCrossfadeSettingsCommand(settings));
    }
    return _acceptOperation(() => _setCrossfadeSettingsCommand(settings));
  }

  Future<void> _setCrossfadeSettingsCommand(CrossfadeSettings settings) {
    settings.validate();
    if (_disposed) return Future.error(StateError('播放器已关闭'));
    final control = _crossfadeControl;
    if (control == null) {
      return Future.error(UnsupportedError('当前播放引擎不支持交叉淡化设置'));
    }
    _crossfadeSettingsChanges++;
    final operation = _pendingCrossfadeSettings.then((_) async {
      if (_disposed) throw StateError('播放器已关闭');
      await _invalidateSuccessor(throwOnFailure: true);
      if (_disposed) throw StateError('播放器已关闭');
      await control.setCrossfadeSettings(settings);
    });
    final completed = operation.whenComplete(() {
      _crossfadeSettingsChanges--;
      if (!_disposed && _crossfadeSettingsChanges == 0) {
        // A rejected setter can still leave an earlier confirmed setting
        // usable. Select strategy from the backend's actual current value.
        _maybePrepareSuccessor();
      }
    });
    _pendingCrossfadeSettings = completed.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    return completed;
  }

  Future<void> _playIndex(
    int index, {
    bool resumeLastPosition = false,
    bool forceRefreshCloudUrl = false,
    Duration? explicitPosition,
    bool rememberShuffle = true,
    bool autoplay = true,
    bool recovering = false,
    bool preserveHistorySuppression = false,
  }) async {
    if (index < 0 || index >= _queue.length) return;
    final historySuppression =
        (recovering || preserveHistorySuppression) &&
            currentTrack?.id == _queue[index].id
        ? _historySuppressions[_requestGeneration]
        : null;
    final pausePreviousSource = _state.status == PlaybackStatus.playing;
    final cancelSuccessor = _invalidateSuccessor(resetSelection: true);
    _saveCurrentHistory();
    final generation = ++_requestGeneration;
    if (historySuppression != null) {
      _historySuppressions[generation] = Set<Object>.of(historySuppression);
    }
    _pruneHistorySuppressions();
    _loadingGeneration = generation;
    _queueIndex = index;
    _selectionNeedsLoad = false;
    _playbackFailure = null;
    _recoveredCurrentTrack = forceRefreshCloudUrl;
    _wantPlaying = autoplay;
    _recoveringPlayback = recovering;

    final track = _queue[index];
    _removedHistoryIds.remove(track.id);
    _historyGenerations[track.id] = generation;
    _nextUp.remove(track.id);
    if (rememberShuffle) _rememberShuffle(track.id);
    _loadLyricsForTrack(track);

    var startPosition =
        explicitPosition ??
        (resumeLastPosition && _repository != null
            ? Duration(
                milliseconds: await _repository.getLastPositionMs(track.id),
              )
            : Duration.zero);
    if (startPosition < Duration.zero ||
        (track.duration != null && startPosition >= track.duration!)) {
      startPosition = Duration.zero;
    }

    if (generation != _requestGeneration || _disposed) return;

    _state = PlaybackState(
      status: autoplay ? PlaybackStatus.loading : PlaybackStatus.paused,
      trackId: track.id,
      position: startPosition,
      duration: track.duration,
    );
    unawaited(_persistSession());
    await _publishMediaQueue(track: track);
    if (generation != _requestGeneration || _disposed) return;
    notifyListeners();

    try {
      await cancelSuccessor;
      if (generation != _requestGeneration || _disposed) return;
      // A source that fails to resolve must not leave the previous song audible
      // behind a new title/error. Successors also wait for an already issued
      // pause, so its eventual completion cannot pause a newer loaded track.
      var sourcePause = _pendingSourcePause;
      if (pausePreviousSource) {
        sourcePause = sourcePause.then((_) async {
          if (!_disposed && generation == _requestGeneration) {
            await _engine.pause();
          }
        });
        _pendingSourcePause = sourcePause.catchError((Object _) {});
      }
      await sourcePause;
      if (generation != _requestGeneration || _disposed) return;
      final source = await _resolveSource(
        track,
        forceRefresh: forceRefreshCloudUrl,
      );
      if (generation != _requestGeneration || _disposed) return;

      await _engine.load(source, position: startPosition);
      if (generation != _requestGeneration || _disposed) return;
      _loadingGeneration = null;

      if (_wantPlaying) {
        await _engine.play();
      }
      if (generation != _requestGeneration || _disposed) return;
      _maybePrepareSuccessor();
    } catch (error) {
      if (generation != _requestGeneration || _disposed) return;
      _playbackFailure = _classifyFailure(error);
      _state = PlaybackState(
        status: PlaybackStatus.error,
        trackId: track.id,
        position: startPosition,
        duration: track.duration,
        errorMessage: _playbackFailure!.message,
      );
      await _publishMediaState();
      if (!_disposed && generation == _requestGeneration) notifyListeners();
    } finally {
      if (_loadingGeneration == generation) _loadingGeneration = null;
    }
  }

  PlaybackSuccessorSelection? _selectSuccessor({required bool autoAdvance}) =>
      selectPlaybackSuccessor(
        queueIds: _queue.map((track) => track.id).toList(),
        currentIndex: _queueIndex,
        repeatOne: _mode.repeatsOne,
        repeatAll: _mode.repeatsAll,
        shuffle: _mode.isShuffle,
        shuffleRepeats: _mode.repeatsAll,
        autoAdvance: autoAdvance,
        nextUp: _nextUp,
        shuffleHistory: _shuffleHistory,
        shuffleCursor: _shuffleCursor,
        shuffleRemaining: _shuffleRemaining,
        choose: _random.nextInt,
      );

  void _commitSuccessorSelection(PlaybackSuccessorSelection selection) {
    if (selection.nextUpConsumed > 0) {
      _nextUp.removeRange(0, min(selection.nextUpConsumed, _nextUp.length));
    }
    if (selection.historyCursor != null) {
      _shuffleCursor = selection.historyCursor!;
    }
    if (selection.reason == SuccessorSelectionReason.shuffleRemaining) {
      _shuffleRemaining
        ..clear()
        ..addAll(selection.remainingAfter);
    }
    _nextSelection = null;
  }

  /// Revoke native permission immediately; cleanup may wait for native I/O.
  /// Keep a shuffle draw across seeks/pauses, but never across queue edits.
  Future<void> _invalidateSuccessor({
    bool queueChanged = false,
    bool resetSelection = false,
    bool throwOnFailure = false,
  }) => _trackOperation(
    () => _invalidateSuccessorCommand(
      queueChanged: queueChanged,
      resetSelection: resetSelection,
      throwOnFailure: throwOnFailure,
    ),
  );

  Future<void> _invalidateSuccessorCommand({
    required bool queueChanged,
    required bool resetSelection,
    required bool throwOnFailure,
  }) {
    final control = _successorControl;
    final previous = _pendingSuccessorCleanup;
    // The adapter reconciles already-loaded native identities and revokes an
    // unstarted candidate in this synchronous call. Keep the existing plan
    // valid until reconciliation finishes; otherwise a legitimate boundary
    // observed during pause/seek/queue edits looks like an unexpected switch.
    final cancellation = control == null
        ? null
        : Future<void>.sync(control.cancelPreparedNext);
    _successorGeneration++;
    if (queueChanged) _queueRevision++;
    if (queueChanged || resetSelection) _nextSelection = null;
    _preparingSuccessor = null;
    _attemptedSuccessor = null;
    _successorPlan = null;
    _successorSelection = null;
    final request = _requestGeneration;
    final successorGeneration = _successorGeneration;
    if (cancellation == null) return previous;
    final cleanup = Future.wait<void>([previous, cancellation])
        .then<void>((_) {});
    final handled = cleanup.catchError((Object error) async {
      if (_disposed ||
          request != _requestGeneration ||
          successorGeneration != _successorGeneration) {
        return;
      }
      _wantPlaying = false;
      try {
        await _engine.pause();
      } catch (_) {}
      if (_disposed ||
          request != _requestGeneration ||
          successorGeneration != _successorGeneration) {
        return;
      }
      _playbackFailure = _classifyFailure(StateError('无法确认下一首准备状态，请重试'));
      _state = _state.copyWith(
        status: PlaybackStatus.error,
        errorMessage: _playbackFailure!.message,
      );
      unawaited(_publishMediaState());
      notifyListeners();
      debugPrint('下一首准备清理失败：${error.runtimeType}');
    });
    _pendingSuccessorCleanup = handled;
    // Most playback operations use the existing safety handler. A settings
    // setter must additionally reject rather than apply after failed cleanup.
    return throwOnFailure ? handled.then<void>((_) => cleanup) : handled;
  }

  /// A new account/session must never inherit a signed, prepared cloud source.
  void invalidateCloudSuccessor() {
    if (_disposed || _closeRequested) return;
    if (_retirementAdmission) throw StateError('播放器正在退休，不能更新下一首');
    _lifecycle.requireActive();
    unawaited(_invalidateSuccessor());
  }

  void _maybePrepareSuccessor() {
    final control = _successorControl;
    if (!_lifecycle.isActive ||
        _retirementAdmission ||
        _disposed ||
        _localSourceRelocation != null ||
        _closeRequested ||
        control == null ||
        !control.successorCapability.nativeAvailable ||
        !_wantPlaying ||
        !isPlaying ||
        _sleepAfterTrack ||
        _selectionNeedsLoad ||
        _loadingGeneration != null ||
        _crossfadeSettingsChanges > 0 ||
        _audioDeviceOperation != null ||
        _successorPlan != null ||
        _preparingSuccessor != null ||
        _attemptedSuccessor == _successorGeneration) {
      return;
    }
    final total = duration;
    if (total <= Duration.zero) return;
    final remainingWallTime = (total - position).inMicroseconds / _playbackRate;
    final lead =
        _crossfadeControl?.successorPreparationLeadTime ??
        const Duration(seconds: 15);
    if (remainingWallTime > lead.inMicroseconds) return;
    final from = control.currentOccurrence;
    if (from == null || from.trackId != currentTrack?.id) return;
    final selection = _nextSelection ??= _selectSuccessor(autoAdvance: true);
    if (selection == null) return;
    final generation = _successorGeneration;
    _preparingSuccessor = generation;
    _attemptedSuccessor = generation;
    unawaited(
      _trackOperation(
        () => _prepareSuccessor(
          control,
          from,
          selection,
          generation,
          _requestGeneration,
          _queueRevision,
        ),
      ),
    );
  }

  Future<void> _prepareSuccessor(
    SuccessorPlaybackControl control,
    PlaybackOccurrence from,
    PlaybackSuccessorSelection selection,
    int generation,
    int playbackGeneration,
    int queueRevision,
  ) async {
    final track = _queue[selection.index];
    final epoch = _cloudGateway.sessionEpoch;
    bool isCurrent() =>
        _lifecycle.isActive &&
        !_retirementAdmission &&
        !_disposed &&
        generation == _successorGeneration &&
        playbackGeneration == _requestGeneration &&
        queueRevision == _queueRevision &&
        (!track.isCloud || epoch == _cloudGateway.sessionEpoch) &&
        identical(from.token, control.currentOccurrence?.token);
    try {
      await _pendingSuccessorCleanup;
      if (!isCurrent()) return;
      final source = await _resolveSource(track, forceRefresh: false);
      if (!isCurrent() || !control.successorCapability.supportsSource(source)) {
        return;
      }
      final plan = SuccessorPlan(
        planToken: Object(),
        fromOccurrence: from,
        toOccurrence: PlaybackOccurrence(trackId: track.id),
        source: source,
        strategy:
            _crossfadeControl?.crossfadeSettings.enabled == true &&
                _crossfadeControl?.crossfadeCapability.available == true
            ? SuccessorTransitionStrategy.crossfade
            : SuccessorTransitionStrategy.nativeQueue,
        crossfadeDuration: _crossfadeControl?.crossfadeSettings.enabled == true
            ? _crossfadeControl!.crossfadeSettings.duration
            : Duration.zero,
      );
      _successorPlan = plan;
      _successorSelection = selection;
      final prepared = await control.prepareNext(plan);
      if (!identical(prepared.planToken, plan.planToken)) {
        throw StateError('播放引擎返回了不匹配的下一首计划');
      }
      // A native identity commit can have happened while prepareNext awaited.
      // Only clean the old token; never cancel a newer accepted candidate.
      if (!isCurrent()) await control.cancelPreparedNext(plan.planToken);
    } catch (error) {
      if (isCurrent()) {
        final plan = _successorPlan;
        _successorPlan = null;
        _successorSelection = null;
        try {
          if (plan != null) await control.cancelPreparedNext(plan.planToken);
        } catch (_) {}
        // Preparation is optional; a failed successor must not interrupt the
        // current song. Its normal completed -> next path remains available.
        debugPrint('下一首提前准备失败：${error.runtimeType}');
      }
    } finally {
      if (_preparingSuccessor == generation) _preparingSuccessor = null;
    }
  }

  void _handleNativeTransition(PlaybackTransition transition) {
    if (!_lifecycle.canPersist || _disposed || _retirementEventsDrained) return;
    if (_retiredRelocationOccurrences.any(
      (token) =>
          identical(token, transition.fromOccurrence.token) ||
          identical(token, transition.toOccurrence.token),
    )) {
      return;
    }
    final plan = _successorPlan;
    final selection = _successorSelection;
    if (plan == null ||
        selection == null ||
        !identical(plan.planToken, transition.planToken) ||
        !identical(
          plan.fromOccurrence.token,
          transition.fromOccurrence.token,
        ) ||
        !identical(plan.toOccurrence.token, transition.toOccurrence.token) ||
        plan.fromOccurrence.trackId != currentTrack?.id ||
        selection.index >= _queue.length ||
        _queue[selection.index].id != transition.toOccurrence.trackId ||
        _sleepAfterTrack) {
      // Never attach a new source's position/audio to the old queue metadata.
      unawaited(_trackOperation(_rejectUnexpectedTransition));
      return;
    }
    final outgoing = currentTrack!;
    if (_historyCountedGeneration == _requestGeneration) {
      if (transition.reason ==
          PlaybackTransitionReason.crossfadeIdentityCommit) {
        _outgoingHistory[transition.fromOccurrence.token] = (
          track: outgoing,
          generation: _requestGeneration,
        );
        _recordHistory(outgoing, transition.outgoingPositionAtCommit);
      } else {
        _recordHistory(outgoing, Duration.zero);
      }
    }
    _commitSuccessorSelection(selection);
    _queueIndex = selection.index;
    _requestGeneration++;
    _pruneHistorySuppressions();
    _successorGeneration++;
    _preparingSuccessor = null;
    _attemptedSuccessor = null;
    _successorPlan = null;
    _successorSelection = null;
    _loadingGeneration = null;
    _selectionNeedsLoad = false;
    _playbackFailure = null;
    _recoveredCurrentTrack = false;
    _recoveringPlayback = false;
    final incoming = currentTrack!;
    _historyGenerations[incoming.id] = _requestGeneration;
    _nextUp.remove(incoming.id);
    if (selection.rememberShuffle) _rememberShuffle(incoming.id);
    _loadLyricsForTrack(incoming);
    _state = PlaybackState(
      status: _wantPlaying ? PlaybackStatus.loading : PlaybackStatus.paused,
      trackId: incoming.id,
      position: transition.incomingPosition,
      duration: incoming.duration,
      playbackRate: _playbackRate,
    );
    _updateActiveLyric(transition.incomingPosition);
    unawaited(_persistSession());
    unawaited(_publishMediaQueue(track: incoming));
    notifyListeners();
  }

  void _handleOutgoingPlaybackEnded(OutgoingPlaybackEnded ended) {
    if (!_lifecycle.canPersist || _retirementEventsDrained) return;
    final pending = _outgoingHistory.remove(ended.occurrence.token);
    if (pending == null || pending.track.id != ended.occurrence.trackId) return;
    _recordHistory(
      pending.track,
      ended.completed ? Duration.zero : ended.finalPosition,
      expectedGeneration: pending.generation,
    );
  }

  Future<void> _rejectUnexpectedTransition() async {
    final generation = _requestGeneration;
    _wantPlaying = false;
    await _invalidateSuccessor();
    if (_disposed || generation != _requestGeneration) return;
    try {
      await _engine.pause();
    } catch (_) {}
    if (_disposed || generation != _requestGeneration) return;
    _playbackFailure = _classifyFailure(StateError('播放顺序已改变，请重试'));
    _state = _state.copyWith(
      status: PlaybackStatus.error,
      errorMessage: _playbackFailure!.message,
    );
    await _publishMediaState();
    if (!_disposed && generation == _requestGeneration) notifyListeners();
  }

  Future<PlaybackSource> _resolveSource(
    MusicTrack track, {
    required bool forceRefresh,
  }) async {
    // This private path belongs to an already accepted selection. Retirement
    // still drains that selection; an unpublished graph has never held it.
    if (!_lifecycle.canPersist) {
      throw StateError('候选运行图不能读取媒体来源');
    }
    if (track.needsRelink) throw const UnresolvedMediaSourceException();
    if (track.isOffline || (track.isCloud && !forceRefresh)) {
      final downloads = _offlineDownloads;
      if (track.isOffline &&
          downloads != null &&
          downloads.connectionState != OfflineConnectionState.ready) {
        throw const OfflineDownloadsUnavailableException();
      }
      final cached = downloads?.connectionState == OfflineConnectionState.ready
          ? await downloads!.resolveLocalSource(track)
          : null;
      if (cached != null) return cached;
      if (track.isOffline) {
        throw StateError('离线文件不存在或校验失败，请重新下载');
      }
    }
    if (track.isLocal) {
      final path = track.filePath.trim();
      final uri = Uri.tryParse(path);
      if (uri?.scheme == 'content') {
        // The Android engine owns a native FD lease for the entire load lifetime.
        return PlaybackSource(trackId: track.id, uri: uri!);
      }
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

  PlaybackFailure _classifyFailure(Object error) {
    final track = currentTrack;
    return classifyPlaybackFailure(
      error,
      isCloud: track?.isCloud ?? false,
      isOffline: track?.isOffline ?? false,
      isContentUri: track?.filePath.startsWith('content:') ?? false,
    );
  }

  void _handleEngineState(PlaybackState incoming) {
    if (!_lifecycle.canPersist ||
        _disposed ||
        _relocationSourceFrozen ||
        _retirementEventsDrained) {
      return;
    }
    final track = currentTrack;
    if (_selectionNeedsLoad || track == null) return;
    final occurrence = incoming.occurrenceToken;
    if (occurrence != null &&
        _retiredRelocationOccurrences.any(
          (token) => identical(token, occurrence),
        )) {
      return;
    }
    if (occurrence != null &&
        !identical(occurrence, _successorControl?.currentOccurrence?.token)) {
      // Repeating the same track ID still starts a fresh occurrence. A state
      // queued before its synchronous identity transition belongs to the old
      // timeline, including old completed/playing notifications.
      return;
    }
    // stop() publishes idle after its generation check. A delayed anonymous
    // engine event cannot identify which track was stopped and must not clear
    // a newer selection.
    if (incoming.trackId == null && incoming.status == PlaybackStatus.idle) {
      return;
    }
    if (incoming.trackId != null && incoming.trackId != track.id) {
      // Ignore stale events from a previously active track.
      return;
    }

    if ((incoming.status == PlaybackStatus.paused ||
            incoming.status == PlaybackStatus.error) &&
        (_successorPlan != null || _preparingSuccessor != null)) {
      // System focus/noisy pauses can enter through a platform wrapper without
      // coordinator.pause(). A resumed occurrence needs a fresh native plan.
      unawaited(_invalidateSuccessor());
    }

    if (incoming.status == PlaybackStatus.loading && !_wantPlaying) {
      incoming = incoming.copyWith(status: PlaybackStatus.paused);
    }

    final failure = incoming.errorMessage != null
        ? _classifyFailure(incoming.errorMessage!)
        : incoming.status == PlaybackStatus.error
        ? _classifyFailure(StateError('Playback failed'))
        : null;
    if (_lifecycle.isActive &&
        !_retirementAdmission &&
        incoming.status == PlaybackStatus.error &&
        track.isCloud &&
        (failure?.refreshCloudSource ?? false) &&
        !_recoveredCurrentTrack) {
      // Short-lived 115 URL may have expired; refresh once and resume position.
      _recoveredCurrentTrack = true;
      _cloudGateway.invalidateDownloadCache(track.id);
      final generation = _requestGeneration;
      unawaited(
        _runSelectionCommand(() async {
          if (_disposed || generation != _requestGeneration) return;
          await _playIndex(
            _queueIndex,
            forceRefreshCloudUrl: true,
            explicitPosition: _state.position,
            autoplay: _wantPlaying,
            recovering: _historyCountedGeneration == _requestGeneration,
            preserveHistorySuppression: true,
          );
        }),
      );
      return;
    }

    _playbackFailure = failure;
    _state = incoming.copyWith(
      playbackRate: _playbackRate,
      errorMessage: failure?.message,
    );
    unawaited(
      _persistSession(throttled: incoming.status == PlaybackStatus.playing),
    );
    _updateActiveLyric(incoming.position);
    unawaited(_publishMediaState());

    if (incoming.status == PlaybackStatus.playing) {
      final now = DateTime.now();
      final firstPlay = _historyCountedGeneration != _requestGeneration;
      if (!(_historySuppressions[_requestGeneration]?.isNotEmpty ?? false) &&
          (firstPlay ||
              now.difference(_lastHistorySave) >=
                  const Duration(seconds: 10))) {
        _historyCountedGeneration = _requestGeneration;
        _lastHistorySave = now;
        _recordHistory(
          track,
          incoming.position,
          increment: firstPlay && !_recoveringPlayback,
        );
      }
      _maybePrepareSuccessor();
    }

    if (_lifecycle.isActive &&
        !_retirementAdmission &&
        incoming.status == PlaybackStatus.completed) {
      _saveCurrentHistory();
      if (_sleepAfterTrack) {
        _setSleepTimerCommand();
        _wantPlaying = false;
      } else {
        unawaited(_runSelectionCommand(() => _nextCommand(autoAdvance: true)));
      }
    }

    notifyListeners();
  }

  void _loadLyricsForTrack(MusicTrack track) {
    _lyrics = LyricsParser.parse(track.lyrics);
    _lyricOffset = _preferences?.lyricOffsetFor(track.id) ?? Duration.zero;
    _activeLyricIndex = _lyrics.activeLineIndexAt(-_lyricOffset);
  }

  Future<void> _publishMediaQueue({
    MusicTrack? track,
    bool clearMetadata = false,
  }) => _trackOperation(
    () => _publishMediaQueueCommand(track: track, clearMetadata: clearMetadata),
  );

  Future<void> _publishMediaQueueCommand({
    MusicTrack? track,
    required bool clearMetadata,
  }) async {
    if (!_lifecycle.isActive || _disposed || _retirementAdmission) return;
    final generation = _requestGeneration;
    try {
      await _mediaSession.updateQueueMetadata(_queue, _queueIndex);
      if (_disposed ||
          _retirementAdmission ||
          generation != _requestGeneration) {
        return;
      }
      await _mediaSession.updateMetadata(
        clearMetadata ? null : track ?? currentTrack,
      );
      if (_disposed ||
          _retirementAdmission ||
          generation != _requestGeneration) {
        return;
      }
      await _publishMediaState();
    } catch (error) {
      // A failed optional OS integration must not prevent audio playback.
      debugPrint('系统媒体队列更新失败：$error');
    }
  }

  Future<void> _publishMediaState() =>
      _trackOperation(_publishMediaStateCommand);

  Future<void> _publishMediaStateCommand() async {
    if (!_lifecycle.isActive || _disposed || _retirementAdmission) return;
    try {
      await _publishMediaSettings();
      await _mediaSession.updatePlaybackState(
        _state.copyWith(playbackRate: _playbackRate),
        canGoNext: canGoNext,
        canGoPrevious: canGoPrevious,
      );
    } catch (error) {
      debugPrint('系统媒体状态更新失败：$error');
    }
  }

  Future<void> _publishMediaSettings({bool strict = false}) async {
    if (_disposed || _retirementAdmission) return;
    final session = _mediaSession;
    if (session is! SystemMediaSettingsPublisher) return;
    try {
      await (session as SystemMediaSettingsPublisher).updatePlaybackSettings(
        SystemMediaPlaybackSettings(
          volume: _muted ? 0 : _volume,
          loopMode: _mode.loopMode,
          shuffle: _mode.isShuffle,
          canSetVolume: true,
          canSetLoopMode: true,
          canSetShuffle: true,
        ),
      );
    } catch (error) {
      if (strict) rethrow;
      debugPrint('系统媒体播放设置更新失败：${error.runtimeType}');
    }
  }

  void _updateActiveLyric(Duration pos) {
    if (!_lyrics.isSynced) return;
    final nextIdx = _lyrics.activeLineIndexAt(pos - _lyricOffset);
    if (nextIdx != _activeLyricIndex) {
      _activeLyricIndex = nextIdx;
    }
  }

  @override
  void notifyListeners() {
    if (_closeRequested) return;
    _notificationDepth++;
    try {
      super.notifyListeners();
    } finally {
      _notificationDepth--;
      if (_notificationDepth == 0 && _closeRequested) super.dispose();
    }
  }

  @override
  void dispose() {
    if (_disposed || _closeRequested) return;
    _closeRequested = true;
    // Install the shared close result before native cancellation can reenter
    // close synchronously through an engine callback.
    final completion = Completer<void>();
    _closing = completion.future;
    // Flutter disallows disposing ChangeNotifier inside its notification loop.
    // Admission closes immediately; release the notifier when that loop exits.
    if (_notificationDepth == 0) super.dispose();
    _sleepTimer?.cancel();
    final relocation = _localSourceRelocation;
    final operation = Future<void>.sync(
      () => _retirementAdmission
          ? _disposeAfterRetirement()
          : relocation == null
          ? _disposeNow()
          : _disposeAfterRelocation(relocation),
    );
    unawaited(
      operation.then(completion.complete, onError: completion.completeError),
    );
    // ChangeNotifier callers cannot await dispose, but an explicit close owner
    // must still receive an unconfirmed native-session release failure.
    unawaited(
      completion.future.then<void>(
        (_) {},
        onError: (Object error, StackTrace _) {
          // Only a final optional session failure can be retried here. An
          // earlier unconfirmed drain must keep its original failure fence.
          if (_nonMediaCloseConfirmed &&
              identical(_closing, completion.future)) {
            _closing = null;
          }
          debugPrint('系统媒体控制释放未确认：${error.runtimeType}');
        },
      ),
    );
  }

  Future<void> _disposeAfterRelocation(Future<void> relocation) async {
    // Do not close native sessions or their database owner underneath an
    // accepted transaction, source reload, or already queued user control.
    await relocation;
    await _disposeNow();
  }

  Future<void> _disposeAfterRetirement() async {
    await drainForRetirement();
    _disposed = true;
    _requestGeneration++;
    await _closeMediaSession();
  }

  Future<void> _disposeNow() {
    _saveCurrentHistory();
    unawaited(_persistSession());
    unawaited(_invalidateSuccessor(resetSelection: true));
    _disposed = true;
    _requestGeneration++;
    return _closeMediaSession();
  }

  /// Allows the application owner to await native session resource cleanup.
  Future<void> close() {
    dispose();
    final existing = _closing;
    if (existing != null) return existing;
    final completion = Completer<void>();
    _closing = completion.future;
    unawaited(() async {
      try {
        await _mediaSession.dispose();
        completion.complete();
      } catch (error, stack) {
        if (identical(_closing, completion.future)) _closing = null;
        completion.completeError(error, stack);
      }
    }());
    return completion.future;
  }

  Future<void> _closeMediaSession() async {
    // An accepted native setter may still finish an outgoing tail. Keep its
    // listeners alive, and never dispose its engine before that setter drains.
    // Failed initial native configuration still settled; disposal of the
    // exact engine remains the graph owner's authoritative retirement proof.
    await _initialEngineConfig.catchError((Object _) {});
    await _drainOperations();
    await _pendingCrossfadeSettings;
    await _audioDeviceOperation?.catchError((Object _) {});
    await _audioDeviceRefreshOperation;
    if (!_retirementEventsDrained) {
      try {
        await _crossfadeControl?.finishOutgoingPlayback();
      } catch (error) {
        debugPrint('旧曲尾部收尾失败：${error.runtimeType}');
      }
    }
    await Future.wait([
      if (_engineSub != null) _engineSub!.cancel(),
      if (_transitionSub != null) _transitionSub!.cancel(),
      if (_outgoingSub != null) _outgoingSub!.cancel(),
      if (_mediaHealthSub != null) _mediaHealthSub!.cancel(),
    ]);
    // Tail events remain subscribed until native finish acknowledges them.
    // Only after their callbacks and every accepted operation stop producing
    // work is it safe to capture the final persistence/history tails.
    await _drainOperations();
    await Future.wait([
      _pendingSuccessorCleanup,
      _pendingPersistence,
      _pendingHistory,
      _pendingSourcePause,
      if (_playbackRateOperation != null)
        _playbackRateOperation!.catchError((Object _) {}),
    ]);
    _nonMediaCloseConfirmed = true;
    await _mediaSession.dispose();
  }
}
