import 'dart:async';

import 'app_dependencies.dart';
import 'app_process_services.dart';

typedef AppGraphFactory = Future<AppDependencies> Function(
  AppProcessServices process,
);

/// Stable process entry point for desktop forwarding and final shutdown.
/// Runtime replacement will build on this owner; individual graphs never own
/// the desktop lock, the system media handler or the Android inbox consumer.
final class AppRuntimeHost {
  AppRuntimeHost({
    required this.process,
    AppGraphFactory? createGraph,
    this._activateWindow,
    List<String> initialAudioPaths = const [],
  }) : _createGraph =
           createGraph ??
           ((process) => AppDependencies.createLive(process: process)),
       _initialPaths = List.unmodifiable(initialAudioPaths) {
    _ready.future.ignore();
    process.attachDesktop(openExternalFiles);
  }

  final AppProcessServices process;
  final AppGraphFactory _createGraph;
  final Future<void> Function()? _activateWindow;
  final List<String> _initialPaths;
  final _ready = Completer<AppDependencies>();
  final _acceptedFiles = <Future<void>>{};
  Future<void> _fileTail = Future.value();
  Future<void>? _starting;
  Future<void>? _closing;
  AppDependencies? _current;
  bool _closingAdmission = false;
  bool _readyForUse = false;
  bool _closed = false;

  AppDependencies get current {
    if (_closingAdmission || !_readyForUse || _current == null) {
      throw StateError('播放器运行图尚不可用');
    }
    return _current!;
  }

  Future<void> start() {
    if (_closingAdmission) return Future.error(StateError('播放器正在关闭'));
    final existing = _starting;
    if (existing != null) return existing;
    final completion = Completer<void>();
    _starting = completion.future;
    unawaited(() async {
      try {
        await _start();
        completion.complete();
      } catch (error, stack) {
        completion.completeError(error, stack);
      }
    }());
    return completion.future;
  }

  Future<void> _start() async {
    try {
      final graph = await _createGraph(process);
      _current = graph;
      if (_closingAdmission) throw StateError('播放器启动已被关闭');
      await graph.audioFiles.initialize(initialPaths: _initialPaths);
      if (_closingAdmission) throw StateError('播放器启动已被关闭');
      _readyForUse = true;
      _ready.complete(graph);
    } catch (error, stack) {
      if (!_ready.isCompleted) _ready.completeError(error, stack);
      rethrow;
    }
  }

  Future<void> openExternalFiles(List<String> paths) {
    if (_closingAdmission || _acceptedFiles.length >= 32) {
      return Future.error(StateError('播放器暂时无法接收音频文件'));
    }
    final selected = List<String>.unmodifiable(paths);
    final settled = Completer<void>();
    // Register before any await or callback can initiate close.
    _acceptedFiles.add(settled.future);
    final operation = _fileTail
        .then((_) async {
          final graph = await _ready.future;
          // Requests admitted while this graph was ready retain their right
          // to finish. Shutdown waits this tail before disposing the graph.
          // Startup waiters instead receive the failed ready completer.
          try {
            await _activateWindow?.call();
          } catch (_) {
            // Desktop focus policy does not revoke a received request.
          }
          if (selected.isNotEmpty) await graph.audioFiles.openPaths(selected);
        })
        .whenComplete(() {
          _acceptedFiles.remove(settled.future);
          settled.complete();
        });
    _fileTail = operation.catchError((Object _) {});
    return operation;
  }

  Future<void> close() {
    final existing = _closing;
    if (existing != null) return existing;
    if (_closed) return Future.value();
    _closingAdmission = true;
    if (!_ready.isCompleted) {
      _ready.completeError(StateError('播放器启动已被关闭'));
    }
    final completion = Completer<void>();
    _closing = completion.future;
    unawaited(() async {
      try {
        await _close();
        completion.complete();
      } catch (error, stack) {
        if (identical(_closing, completion.future)) _closing = null;
        completion.completeError(error, stack);
      }
    }());
    return completion.future;
  }

  Future<void> _close() async {
    await process.stopDesktopRequests();
    await _starting?.catchError((Object _) {});
    await Future.wait(_acceptedFiles.toList());
    // An unconfirmed native disposal retains process services and the election
    // lock. Retrying shutdown must confirm that exact graph before proceeding.
    final graph = _current;
    try {
      await graph?.dispose();
    } catch (_) {
      if (!(graph?.hasReleasedGraphResources ?? false)) rethrow;
      // Native audio/readers are gone. The real process session can now
      // confirm its own final cleanup even if graph lease clearing failed.
    }
    await process.close();
    _closed = true;
  }
}
