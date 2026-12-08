import 'dart:async';

import '../core/network/cloud115_gateway.dart';
import '../core/network/cloud115_content_identity.dart';
import '../core/network/open115_exception.dart';
import '../core/network/open115_models.dart';
import '../features/library/domain/music_track.dart';
import '../features/playback/domain/playback_source.dart';

/// Public gateway access for one player graph. Internal scanners, sources and
/// download owners retain the raw gateway until their own work has drained.
/// This view owns admission and accepted calls, never the gateway's lifetime.
final class AppGatewayCommands
    implements Cloud115Gateway, Cloud115FreshContentGateway {
  AppGatewayCommands({required this._gateway});

  final Cloud115Gateway _gateway;
  final _accepted = <Future<void>>{};
  Future<void>? _draining;
  bool _accepting = true;

  @override
  int get sessionEpoch => _gateway.sessionEpoch;

  void _requireAdmission() {
    if (!_accepting) throw StateError('云端运行图正在关闭');
  }

  T _runSync<T>(T Function() action) {
    _requireAdmission();
    final completion = Completer<void>();
    _accepted.add(completion.future);
    try {
      return action();
    } finally {
      _accepted.remove(completion.future);
      completion.complete();
    }
  }

  Future<T> _run<T>(Future<T> Function() action) {
    try {
      _requireAdmission();
    } catch (error, stack) {
      return Future.error(error, stack);
    }
    // A gateway may synchronously invoke progress/cancellation callbacks before
    // returning its Future. Register first so reentrant retirement owns it.
    final completion = Completer<void>();
    _accepted.add(completion.future);
    void release() {
      _accepted.remove(completion.future);
      completion.complete();
    }

    try {
      final operation = action();
      unawaited(
        operation.then<void>(
          (_) => release(),
          onError: (Object _, StackTrace _) => release(),
        ),
      );
      return operation;
    } catch (error, stack) {
      release();
      return Future.error(error, stack);
    }
  }

  @override
  void registerKnownTrack(MusicTrack track) =>
      _runSync(() => _gateway.registerKnownTrack(track));

  @override
  void invalidateDownloadCache([String? trackId]) =>
      _runSync(() => _gateway.invalidateDownloadCache(trackId));

  @override
  Future<List<MusicTrack>> listTracks(String directoryId) =>
      _run(() => _gateway.listTracks(directoryId));

  @override
  Future<List<MusicTrack>> listTracksWithProgress(
    String directoryId, {
    void Function(int scannedFolders, int foundTracks)? onProgress,
    bool Function()? isCancelled,
  }) => _run(
    () => _gateway.listTracksWithProgress(
      directoryId,
      onProgress: onProgress,
      isCancelled: isCancelled,
    ),
  );

  @override
  Future<List<CloudFolder>> listFolders(String parentId) =>
      _run(() => _gateway.listFolders(parentId));

  @override
  Future<MusicTrack> getTrack(String trackId) =>
      _run(() => _gateway.getTrack(trackId));

  @override
  bool isContentIdentityCurrent(Cloud115ContentIdentity identity) =>
      _runSync(() {
        final gateway = _gateway;
        if (gateway is! Cloud115FreshContentGateway) return false;
        return (gateway as Cloud115FreshContentGateway)
            .isContentIdentityCurrent(identity);
      });

  @override
  Future<Cloud115ContentIdentity> fetchFreshContentIdentity(
    String trackId, {
    bool Function()? isCancelled,
  }) => _run(() async {
    final gateway = _gateway;
    if (gateway is! Cloud115FreshContentGateway) {
      throw const Open115Exception(
        kind: Open115ErrorKind.apiError,
        message: '115 当前来源不支持完整内容验证',
      );
    }
    final freshGateway = gateway as Cloud115FreshContentGateway;
    bool cancelled() => !_accepting || (isCancelled?.call() ?? false);
    final identity = await freshGateway.fetchFreshContentIdentity(
      trackId,
      isCancelled: cancelled,
    );
    if (cancelled() || !isContentIdentityCurrent(identity)) {
      throw const Open115Exception(
        kind: Open115ErrorKind.cancelled,
        message: '115 内容验证已取消',
      );
    }
    return identity;
  });

  @override
  Future<MusicTrack> enrichTrack(
    MusicTrack track, {
    bool Function()? isCancelled,
  }) => _run(() => _gateway.enrichTrack(track, isCancelled: isCancelled));

  @override
  Future<List<MusicTrack>> enrichTracks(
    List<MusicTrack> tracks, {
    bool Function()? isCancelled,
    void Function(int completed, int total)? onProgress,
  }) => _run(
    () => _gateway.enrichTracks(
      tracks,
      isCancelled: isCancelled,
      onProgress: onProgress,
    ),
  );

  @override
  Future<PlaybackSource> resolvePlayback(
    String trackId, {
    String? pickCode,
    bool forceRefresh = false,
  }) => _run(
    () => _gateway.resolvePlayback(
      trackId,
      pickCode: pickCode,
      forceRefresh: forceRefresh,
    ),
  );

  /// Pure admission closure. Accepted requests retain their original progress
  /// and cancellation callbacks; retirement does not invent a cancellation.
  void beginRetirement() => _accepting = false;

  /// Cloud pagination is normalized to Futures by Cloud115Gateway. Waiting the
  /// whole accepted Future includes every page and any internal authenticated
  /// refresh it starts. The account owner is drained afterwards by composition.
  Future<void> drainAccepted() {
    beginRetirement();
    final existing = _draining;
    if (existing != null) return existing;
    final completion = Completer<void>();
    _draining = completion.future;
    unawaited(() async {
      try {
        while (_accepted.isNotEmpty) {
          await Future.wait(_accepted.toList());
        }
        completion.complete();
      } catch (error, stack) {
        completion.completeError(error, stack);
      } finally {
        if (identical(_draining, completion.future)) _draining = null;
      }
    }());
    return completion.future;
  }
}
