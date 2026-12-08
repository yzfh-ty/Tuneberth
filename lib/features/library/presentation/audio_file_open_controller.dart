import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';

import '../../../core/lifecycle/runtime_graph_lifecycle.dart';
import '../../../core/network/open115_config.dart';
import '../../playback/presentation/playback_coordinator.dart';
import '../data/android_audio_open.dart';
import '../data/android_saf_library.dart';
import '../domain/music_track.dart';
import 'library_controller.dart';

typedef AudioFilesPicker = Future<List<String>> Function();

final class AudioFileOpenNotice {
  const AudioFileOpenNotice(this.sequence, this.message);

  final int sequence;
  final String message;
}

/// One app-wide owner serializes picker, startup and Android external requests.
/// Opening a file never expands the user's selection to its parent directory.
class AudioFileOpenController extends ChangeNotifier {
  AudioFileOpenController({
    required LibraryController library,
    required PlaybackCoordinator playback,
    AndroidSafLibrary? safLibrary,
    AndroidAudioOpenConnection? androidOpen,
    AudioFilesPicker? picker,
    bool allowPlatformAudioOpen = true,
    RuntimeGraphLifecycle? lifecycle,
    // Keep public dependency names available for embedding and tests.
    // ignore: prefer_initializing_formals
  }) : _library = library,
       // ignore: prefer_initializing_formals
       _playback = playback,
       _safLibrary = safLibrary,
       _androidOpen =
           androidOpen ??
           (allowPlatformAudioOpen && Platform.isAndroid && safLibrary != null
               ? AndroidAudioOpen()
               : null),
       _picker = picker ?? _pickDesktopFiles,
       _lifecycle = lifecycle ?? RuntimeGraphLifecycle.active();

  final LibraryController _library;
  final PlaybackCoordinator _playback;
  final AndroidSafLibrary? _safLibrary;
  AndroidAudioOpenConnection? _androidOpen;
  final AudioFilesPicker _picker;
  final RuntimeGraphLifecycle _lifecycle;
  StreamSubscription<AndroidAudioOpenRequest>? _requests;
  Future<void>? _initialization;
  Future<void> _pending = Future.value();
  Future<void>? _pickerOperation;
  Future<void>? _closing;
  Future<void>? _retirementDrain;
  final _acceptedRequestIds = <String>{};
  var _pendingCount = 0;
  var _picking = false;
  var _accepting = true;
  var _closed = false;
  var _noticeSequence = 0;
  AudioFileOpenNotice? _notice;

  bool get _canAccept => _accepting && _lifecycle.isActive;

  /// Ownership moves before initialization, so closing or abandoning the
  /// candidate releases this exact lease even if activation never completes.
  /// No listener, inbox read, receipt or audio request starts here.
  void installAndroidOpenForActivation(AndroidAudioOpenConnection androidOpen) {
    if (_lifecycle.phase != RuntimeGraphPhase.activating ||
        !_accepting ||
        _closed ||
        _closing != null ||
        _initialization != null) {
      throw StateError('音频收件箱只能在候选播放器激活时安装');
    }
    final previous = _androidOpen;
    if (previous != null && !identical(previous, androidOpen)) {
      throw StateError('候选播放器已安装其他音频收件箱');
    }
    _androidOpen = androidOpen;
  }

  bool get isOpening => _picking || _pendingCount > 0;
  AudioFileOpenNotice? get notice => _notice;

  Future<void> waitForIdle() => _pending;

  /// Foreground recovery retries durable receipts and pulls retained requests;
  /// it never replays the audio for an already handled delivery.
  Future<void> refreshExternalRequests() async {
    if (!_canAccept || _initialization == null || _androidOpen == null) return;
    try {
      await _initialization;
      if (_canAccept) await _androidOpen!.refresh();
    } catch (_) {
      _report('音频收件箱暂时无法读取，请检查应用存储空间后重试。');
    }
  }

  static Future<List<String>> _pickDesktopFiles() async {
    final files = await FilePicker.pickFiles(
      dialogTitle: '打开音频文件',
      type: FileType.custom,
      allowedExtensions: Open115Config.audioExtensions.toList()..sort(),
    );
    return [
      for (final file in files)
        if (file.path != null && file.path!.isNotEmpty) file.path!,
    ];
  }

  Future<void> initialize({List<String> initialPaths = const []}) {
    if (!_lifecycle.isActive) {
      return Future.error(StateError('音频打开服务尚未激活'));
    }
    return _initialization ??= _initialize(initialPaths);
  }

  Future<void> _initialize(List<String> initialPaths) async {
    if (!_canAccept) return;
    final android = _androidOpen;
    if (android != null) {
      _requests = android.requests.listen(
        (request) {
          if (!_canAccept || !_acceptedRequestIds.add(request.id)) return;
          while (_acceptedRequestIds.length > 512) {
            _acceptedRequestIds.remove(_acceptedRequestIds.first);
          }
          unawaited(
            _schedule(
              (library, playback) =>
                  _openAndroidRequest(request, library, playback),
            ),
          );
        },
        onError: (Object error) {
          unawaited(
            _schedule((library, playback) async {
              _report(
                error is AndroidAudioOpenException &&
                        (error.code == 'INBOX_FULL' ||
                            error.code == 'INBOX_WRITE_FAILED')
                    ? error.message
                    : '无法读取外部音频，请从“打开音频文件”重新选择。',
              );
            }),
          );
        },
      );
      try {
        await android.initialize();
      } catch (_) {
        _report('无法接收外部音频，请从“打开音频文件”重新选择。');
      }
    }
    if (_canAccept && initialPaths.isNotEmpty) await openPaths(initialPaths);
  }

  Future<void> pickAndOpen() {
    if (!_lifecycle.isActive) {
      return Future.error(StateError('音频打开服务尚未激活'));
    }
    if (!_accepting || isOpening) return Future.value();
    final completion = Completer<void>();
    _pickerOperation = completion.future;
    _picking = true;
    unawaited(
      _pickAndOpen().then(
        completion.complete,
        onError: completion.completeError,
      ),
    );
    return completion.future;
  }

  Future<void> _pickAndOpen() async {
    notifyListeners();
    try {
      if (!_canAccept) return;
      final android = _androidOpen;
      if (android != null) {
        // The picker emits the same acknowledged request format as external
        // opens; its URIs must not also be opened through a second code path.
        await android.pickAudioFiles();
      } else {
        final paths = await _picker();
        if (_canAccept && paths.isNotEmpty) await openPaths(paths);
      }
    } catch (_) {
      _report('无法打开文件选择器，请稍后重试。');
    } finally {
      _picking = false;
      if (_canAccept) notifyListeners();
    }
  }

  Future<void> openPaths(List<String> paths) {
    if (!_lifecycle.isActive) {
      return Future.error(StateError('音频打开服务尚未激活'));
    }
    final selected = List<String>.unmodifiable(paths);
    if (!_accepting || selected.isEmpty) return Future.value();
    return _schedule(
      (library, playback) => _openPaths(selected, library, playback),
    );
  }

  /// A process request reserves its complete graph continuation synchronously,
  /// including a window-focus or ordering wait. Retirement may fence public
  /// commands immediately afterward without revoking this accepted request.
  /// Empty requests still reserve their activation acknowledgement.
  Future<void> dispatchExternalPaths(
    List<String> paths, {
    Future<void> Function()? beforeOpen,
  }) {
    if (!_canAccept) return Future.error(StateError('播放器不能接收外部音频请求'));
    final selected = List<String>.unmodifiable(paths);
    return _schedule((library, playback) async {
      await beforeOpen?.call();
      if (selected.isNotEmpty) await _openPaths(selected, library, playback);
    });
  }

  Future<void> _openPaths(
    List<String> selected,
    LibraryContinuation library,
    PlaybackContinuation playback,
  ) async {
    final result = await library.importLocalFiles(selected);
    if (_closed) return;
    if (result.tracks.isEmpty) {
      _report(result.message);
      return;
    }
    await playback.playQueue(
      result.tracks.map(_library.effectiveTrack).toList(),
    );
    if (_closed) return;
    _report(
      result.failedCount + result.unsupportedCount + result.skippedCount > 0
          ? '已打开 ${result.tracks.length} 首。${result.message}'
          : '已打开 ${result.tracks.length} 首音频。',
    );
  }

  Future<void> _openAndroidRequest(
    AndroidAudioOpenRequest request,
    LibraryContinuation library,
    PlaybackContinuation playback,
  ) async {
    final saf = _safLibrary;
    if (saf == null) {
      _report('此设备无法读取外部音频。');
      await _acknowledgeHandled(request.id);
      return;
    }
    final opened = <MusicTrack>[];
    final persistent = <MusicTrack>[];
    final temporaryIds = <String>{};
    final seen = <String>{};
    var failures = 0;
    for (final uri in request.uris) {
      if (_closed) return;
      try {
        final document = await saf.readDocument(uri);
        if (_closed) return;
        // A recovered reference is not a surviving URI grant. Only documents
        // whose current access is durable can be imported after restart.
        if (request.recovered && !document.persistedRead) {
          failures++;
          continue;
        }
        final track = document.track.copyWith(
          isTemporary: !document.persistedRead,
        );
        if (!seen.add(track.id)) continue;
        opened.add(track);
        if (document.persistedRead) {
          persistent.add(track);
        } else {
          temporaryIds.add(track.id);
        }
      } catch (_) {
        failures++;
      }
    }
    final persisted = persistent.isEmpty
        ? const <MusicTrack>[]
        : (await library.importLocalTracks(persistent)).tracks;
    if (_closed) return;
    final byId = {for (final track in persisted) track.id: track};
    final queue = <MusicTrack>[
      for (final track in opened)
        if (temporaryIds.contains(track.id))
          track
        else if (byId.containsKey(track.id))
          byId[track.id]!,
    ];
    failures += persistent.length - persisted.length;
    if (request.recovered) {
      _report(
        queue.isNotEmpty
            ? '已恢复 ${queue.length} 首待处理音频到曲库，播放保持当前状态。'
                  '${failures > 0 ? '$failures 项访问权限失效或无法保存，请重新选择。' : ''}'
            : '恢复的音频无法读取或权限已失效，请从“打开音频文件”重新选择。',
      );
    } else if (queue.isNotEmpty) {
      await playback.playQueue(queue.map(_library.effectiveTrack).toList());
      if (_closed) return;
      final parts = <String>[
        '已打开 ${queue.length} 首音频。',
        if (failures > 0) '$failures 项无法读取或保存。',
        if (temporaryIds.isNotEmpty) '部分文件仅有临时访问权限，未加入曲库；下次使用请重新打开。',
      ];
      _report(parts.join());
    } else {
      _report('未能打开音频，请确认文件格式与访问权限后重新选择。');
    }
    await _acknowledgeHandled(request.id);
  }

  Future<void> _acknowledgeHandled(String id) async {
    try {
      await _androidOpen?.acknowledge(id);
    } catch (_) {
      _report('音频请求已处理，收件确认暂未保存；返回应用前台时会重试确认。');
    }
  }

  Future<void> _schedule(
    Future<void> Function(LibraryContinuation, PlaybackContinuation) operation,
  ) {
    if (!_canAccept) return Future.value();
    _pendingCount++;
    final previous = _pending;
    // Reserve both downstream continuations before any asynchronous document
    // read or queue wait. Retirement drains the complete accepted producer,
    // including its later import/play handoff, rather than just today's tails.
    final task = _library.withAcceptedContinuation(
      (library) => _playback.withAcceptedContinuation(
        (playback) => previous.then((_) async {
          if (_closed) return;
          try {
            await operation(library, playback);
          } catch (_) {
            _report('打开音频失败，原有文件与曲库已保留，请检查后重试。');
          }
        }),
      ),
    );
    _pending = task.whenComplete(() {
      _pendingCount--;
      if (_canAccept) notifyListeners();
    });
    // Publish only after registering this task. A synchronous listener can
    // enqueue another open or start shutdown from the very first busy event.
    notifyListeners();
    return _pending;
  }

  void _report(String message) {
    if (!_canAccept) return;
    _notice = AudioFileOpenNotice(++_noticeSequence, message);
    notifyListeners();
  }

  /// Stop new admission first, then finish the actual handling and receipts of
  /// accepted requests before their graph and database can be closed.
  Future<void> close() => _closing ??= _close();

  void beginRetirement() {
    _accepting = false;
  }

  /// Withdraw request admission without releasing the process inbox lease.
  /// Already accepted requests retain their exact import/play/receipt work;
  /// new native deliveries stay unacknowledged for the next graph.
  Future<void> drainForRetirement() {
    beginRetirement();
    return _retirementDrain ??= _drainForRetirement();
  }

  Future<void> _drainForRetirement() async {
    await _requests?.cancel();
    await _initialization?.catchError((Object _) {});
    await _pickerOperation?.catchError((Object _) {});
    await _pending;
  }

  Future<void> _close() async {
    await drainForRetirement();
    _closed = true;
    await _androidOpen?.dispose();
    super.dispose();
  }
}
