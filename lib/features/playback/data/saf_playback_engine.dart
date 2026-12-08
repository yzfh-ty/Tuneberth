import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../library/data/android_saf_library.dart';
import '../domain/crossfade_control.dart';
import '../domain/playback_engine.dart';
import '../domain/playback_source.dart';
import '../domain/playback_transition.dart';

/// Serializes source replacement so borrowed Android descriptors outlive mpv.
class SafPlaybackEngine
    implements
        PlaybackEngine,
        PlaybackRateControl,
        SuccessorPlaybackControl,
        CrossfadeControl {
  SafPlaybackEngine({required this._engine, required this._library}) {
    _retirementSubscription = _lifetime?.retiredOccurrences.listen(
      _onSourceRetired,
    );
  }

  final PlaybackEngine _engine;
  final AndroidSafLibrary _library;
  Future<void> _operations = Future.value();
  final _leases = <AndroidPlaybackLease>[];
  final _leaseOwners = Map<Object, AndroidPlaybackLease>.identity();
  final _successorOwners = Map<Object, Object>.identity();
  final _failedReleases = Set<AndroidPlaybackLease>.identity();
  final _awaitingRetirement = Set<Object>.identity();
  final _earlyRetirements = Set<Object>.identity();
  StreamSubscription<PlaybackOccurrence>? _retirementSubscription;
  int _generation = 0;
  bool _sourceChanging = false;
  bool _disposed = false;
  bool _registeringPrimary = false;
  bool _nativeDisposed = false;
  Future<void>? _closing;
  int _successorGeneration = 0;
  final _pendingSuccessors = Set<Object>.identity();
  final _cancelledSuccessors = Set<Object>.identity();

  SuccessorPlaybackControl? get _successor =>
      _engine is SuccessorPlaybackControl
      ? _engine as SuccessorPlaybackControl
      : null;

  NativeSourceLifetimeControl? get _lifetime =>
      _engine is NativeSourceLifetimeControl
      ? _engine as NativeSourceLifetimeControl
      : null;

  CrossfadeControl? get _crossfade =>
      _engine is CrossfadeControl ? _engine as CrossfadeControl : null;

  @override
  CrossfadeSettings get crossfadeSettings =>
      _crossfade?.crossfadeSettings ?? const CrossfadeSettings();

  @override
  CrossfadeCapability get crossfadeCapability {
    final native =
        _crossfade?.crossfadeCapability ?? CrossfadeCapability.unsupported;
    final currentLease = _leaseOwners[currentOccurrence?.token];
    final safe =
        !_disposed &&
        !_sourceChanging &&
        _failedReleases.isEmpty &&
        _awaitingRetirement.isEmpty &&
        (currentLease == null ||
            (currentLease.seekable &&
                _lifetime != null &&
                native.supportsFileDescriptors));
    return CrossfadeCapability(
      available: native.available && safe,
      outputVerified: native.outputVerified,
      supportsHttpSources: native.supportsHttpSources,
      supportsFileDescriptors:
          native.supportsFileDescriptors && _lifetime != null,
      unavailableReason: safe ? native.unavailableReason : '文档资源尚未确认可定位或安全退休',
    );
  }

  @override
  Duration get successorPreparationLeadTime =>
      _crossfade?.successorPreparationLeadTime ?? const Duration(seconds: 15);

  @override
  Stream<OutgoingPlaybackEnded> get outgoingPlaybackEnded =>
      _crossfade?.outgoingPlaybackEnded ?? const Stream.empty();

  @override
  Future<void> setCrossfadeSettings(CrossfadeSettings settings) {
    final control = _crossfade;
    if (_disposed || control == null) {
      return Future.error(UnsupportedError('当前播放引擎不支持交叉淡化'));
    }
    return _setting(() => control.setCrossfadeSettings(settings));
  }

  @override
  Future<void> finishOutgoingPlayback() =>
      _crossfade?.finishOutgoingPlayback() ?? Future.value();

  @override
  SuccessorCapability get successorCapability {
    final native =
        _successor?.successorCapability ?? SuccessorCapability.unsupported;
    if (_disposed ||
        _sourceChanging ||
        _failedReleases.isNotEmpty ||
        _awaitingRetirement.isNotEmpty) {
      return const SuccessorCapability(
        nativeAvailable: false,
        unavailableReason: '文档播放资源正在切换或等待安全释放',
      );
    }
    final canBorrowDescriptors =
        _lifetime != null && native.supportsFileDescriptors;
    final currentLease = _leaseOwners[currentOccurrence?.token];
    if (currentLease != null &&
        (!currentLease.seekable || !canBorrowDescriptors)) {
      return const SuccessorCapability(
        nativeAvailable: false,
        unavailableReason: '当前文档提供方未提供已验证的可定位连续播放来源',
      );
    }
    return SuccessorCapability(
      nativeAvailable: native.nativeAvailable,
      // A prepared content candidate also borrows an FD with native prefetch
      // disabled. Verification for a file-only path cannot cover that edge.
      gaplessVerified: native.gaplessVerified && _leases.isEmpty,
      unavailableReason: native.unavailableReason,
      supportsHttpSources: native.supportsHttpSources,
      supportsFileDescriptors: native.supportsFileDescriptors,
      supportsContentUris: canBorrowDescriptors,
    );
  }

  @override
  PlaybackOccurrence? get currentOccurrence => _successor?.currentOccurrence;

  @override
  Stream<PlaybackTransition> get transitions =>
      _successor?.transitions ?? const Stream.empty();

  @override
  Future<PreparedSuccessor> prepareNext(SuccessorPlan plan) {
    if (_pendingSuccessors.contains(plan.planToken) ||
        _leaseOwners.containsKey(plan.toOccurrence.token)) {
      return Future.error(StateError('下一首文档计划已存在'));
    }
    final generation = _generation;
    final successorGeneration = _successorGeneration;
    _pendingSuccessors.add(plan.planToken);
    return _enqueue(() async {
      bool isCurrent() =>
          !_disposed &&
          generation == _generation &&
          successorGeneration == _successorGeneration &&
          !_cancelledSuccessors.contains(plan.planToken);
      if (!isCurrent() ||
          _leaseOwners.containsKey(plan.toOccurrence.token) ||
          !identical(currentOccurrence?.token, plan.fromOccurrence.token) ||
          identical(plan.fromOccurrence.token, plan.toOccurrence.token) ||
          plan.toOccurrence.trackId != plan.source.trackId ||
          !successorCapability.supportsSource(plan.source)) {
        throw StateError('当前音源不支持安全的下一首提前准备');
      }
      AndroidPlaybackLease? lease;
      var forwarded = plan;
      var handedToNative = false;
      try {
        if (plan.source.uri.isScheme('content')) {
          lease = await _library.openPlayback(plan.source.uri);
          _leases.add(lease);
          if (!isCurrent()) throw StateError('下一首文档计划已失效');
          if (!lease.seekable) {
            throw UnsupportedError('文档提供方不支持可定位的下一首提前准备');
          }
          _leaseOwners[plan.toOccurrence.token] = lease;
          _successorOwners[plan.planToken] = plan.toOccurrence.token;
          forwarded = SuccessorPlan(
            planToken: plan.planToken,
            fromOccurrence: plan.fromOccurrence,
            toOccurrence: plan.toOccurrence,
            source: PlaybackSource(
              trackId: plan.source.trackId,
              uri: lease.uri,
              headers: plan.source.headers,
              expiresAt: plan.source.expiresAt,
            ),
            strategy: plan.strategy,
            crossfadeDuration: plan.crossfadeDuration,
          );
        }
        // Opening a provider is asynchronous. Neither its result nor an old
        // plan may enter native playback after a pause/load/cancel supersedes
        // it, or after native playback already moved to another occurrence.
        if (!isCurrent() ||
            !identical(currentOccurrence?.token, plan.fromOccurrence.token)) {
          throw StateError('下一首文档计划已失效');
        }
        handedToNative = true;
        final prepared = await _successor!.prepareNext(forwarded);
        if (!isCurrent()) {
          await _successor!.cancelPreparedNext(plan.planToken);
          throw StateError('下一首文档计划已失效');
        }
        return prepared;
      } catch (_) {
        if (lease != null) {
          if (handedToNative) {
            // A rejected append may still own a descriptor. Cancellation is
            // required, but only the lifetime adapter can confirm every
            // native reader has retired. Retain the lease if it cannot.
            _awaitingRetirement.add(plan.toOccurrence.token);
            try {
              await _successor!.cancelPreparedNext(plan.planToken);
            } catch (_) {}
          } else {
            await _release([lease]);
          }
        }
        rethrow;
      }
    }).whenComplete(() {
      _pendingSuccessors.remove(plan.planToken);
      _cancelledSuccessors.remove(plan.planToken);
    });
  }

  void _onSourceRetired(PlaybackOccurrence occurrence) {
    if (_disposed) return;
    if (!_leaseOwners.containsKey(occurrence.token)) {
      // load publishes its occurrence synchronously, but may also retire it
      // before returning its Future. Keep those events until ownership binds.
      if (_registeringPrimary) _earlyRetirements.add(occurrence.token);
      return;
    }
    _queueRetiredRelease(occurrence.token);
  }

  void _queueRetiredRelease(Object token) {
    unawaited(
      _enqueue(() async {
        final lease = _leaseOwners[token];
        if (lease != null) await _release([lease]);
      }).catchError((Object error) {
        // Closing a retired descriptor must not interrupt a successfully
        // playing successor. Keep the failed lease for stop/dispose retry.
        debugPrint('旧文档播放资源释放失败：${error.runtimeType}');
      }),
    );
  }

  void _registerPrimaryLease(
    AndroidPlaybackLease lease,
    Object? previousToken,
  ) {
    final occurrence = currentOccurrence;
    if (occurrence == null || identical(occurrence.token, previousToken)) {
      // An engine without a published identity cannot prove this descriptor's
      // retirement. Keep it until native disposal rather than guessing.
      return;
    }
    _leaseOwners[occurrence.token] = lease;
    if (_earlyRetirements.remove(occurrence.token)) {
      _queueRetiredRelease(occurrence.token);
    }
  }

  void _awaitRetirement(Iterable<AndroidPlaybackLease> leases) {
    final pending = Set<AndroidPlaybackLease>.identity()..addAll(leases);
    for (final owner in _leaseOwners.entries) {
      if (pending.contains(owner.value)) _awaitingRetirement.add(owner.key);
    }
  }

  Future<void> _retryFailedReleases() async {
    try {
      await _release(_failedReleases.toList());
    } catch (error) {
      // These leases are already proven retired. Cleanup retries must not
      // turn a successfully loaded replacement into a playback failure.
      debugPrint('旧文档播放资源释放失败：${error.runtimeType}');
    }
  }

  @override
  Future<void> cancelPreparedNext([Object? planToken]) {
    if (planToken == null) {
      _successorGeneration++;
      _cancelledSuccessors.clear();
    } else if (_pendingSuccessors.contains(planToken)) {
      _cancelledSuccessors.add(planToken);
    }
    // Let native reconcile an already-loaded boundary before deciding which
    // candidate remains unstarted. Permission is revoked synchronously;
    // retirement alone owns FD release. Until then, do not accumulate another
    // candidate descriptor behind one whose cancellation has not retired.
    final cancellation =
        _successor?.cancelPreparedNext(planToken) ?? Future<void>.value();
    final active = currentOccurrence?.token;
    for (final owner in _successorOwners.entries) {
      if ((planToken == null || identical(planToken, owner.key)) &&
          !identical(active, owner.value)) {
        _awaitingRetirement.add(owner.value);
      }
    }
    return cancellation;
  }

  Future<T> _enqueue<T>(Future<T> Function() operation) {
    final result = _operations.then<T>((_) => operation());
    _operations = result.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    return result;
  }

  Future<void> _release(List<AndroidPlaybackLease> leases) async {
    Object? firstError;
    StackTrace? firstStack;
    for (final lease in leases) {
      try {
        // The native operation is idempotent. Going through the adapter also
        // permits retry after a previous channel/close failure; lease.release()
        // alone deliberately memoizes its first completion, including errors.
        await _library.releasePlayback(lease.id);
        _leases.remove(lease);
        _failedReleases.remove(lease);
        final retired = [
          for (final owner in _leaseOwners.entries)
            if (identical(owner.value, lease)) owner.key,
        ];
        for (final token in retired) {
          _leaseOwners.remove(token);
          _awaitingRetirement.remove(token);
          _successorOwners.removeWhere((_, owner) => identical(owner, token));
        }
      } catch (error, stack) {
        _failedReleases.add(lease);
        firstError ??= error;
        firstStack ??= stack;
      }
    }
    if (firstError != null) Error.throwWithStackTrace(firstError, firstStack!);
  }

  @override
  Stream<PlaybackState> get states => _engine.states;

  @override
  Future<void> load(
    PlaybackSource source, {
    Duration position = Duration.zero,
  }) {
    if (_disposed) return Future.value();
    final generation = ++_generation;
    _sourceChanging = true;
    final cancellation = cancelPreparedNext();
    return _enqueue(() async {
      try {
        await cancellation;
        if (_disposed || generation != _generation) return;
        final old = _leases.toList();
        AndroidPlaybackLease? lease;
        if (source.uri.scheme == 'content') {
          lease = await _library.openPlayback(source.uri);
          _leases.add(lease);
          if (_disposed || generation != _generation) {
            await _release([lease]);
            return;
          }
        }
        try {
          final previousToken = currentOccurrence?.token;
          late final Future<void> loading;
          _registeringPrimary = _lifetime != null;
          try {
            loading = _engine.load(
              lease == null
                  ? source
                  : PlaybackSource(
                      trackId: source.trackId,
                      uri: lease.uri,
                      headers: source.headers,
                      expiresAt: source.expiresAt,
                    ),
              position: position,
            );
          } finally {
            // Native load establishes occurrence identity before its first
            // await. Bind now, including when its Future later fails.
            if (lease != null) _registerPrimaryLease(lease, previousToken);
            _registeringPrimary = false;
            _earlyRetirements.clear();
          }
          await loading;
        } catch (_) {
          // A failed open may still own its descriptor. A stop command only
          // requests unload; lifetime-aware engines must confirm retirement.
          try {
            await _engine.stop();
            if (_lifetime == null) {
              await _release(_leases.toList());
            } else {
              _awaitRetirement(_leases);
              await _retryFailedReleases();
            }
          } catch (_) {
            // Retain every possibly borrowed lease until confirmed retired.
          }
          rethrow;
        }
        if (_lifetime == null) {
          // Preserve the established full-unload boundary for legacy engines
          // that do not expose occurrence reader lifetime.
          await _release(old);
        } else {
          _awaitRetirement(old);
          await _retryFailedReleases();
        }
      } finally {
        if (generation == _generation) _sourceChanging = false;
      }
    });
  }

  @override
  Future<void> stop() {
    if (_disposed) return Future.value();
    final generation = ++_generation;
    _sourceChanging = true;
    final cancellation = cancelPreparedNext();
    return _enqueue(() async {
      try {
        await cancellation;
        if (_disposed) return;
        await _engine.stop();
        if (_lifetime == null) {
          await _release(_leases.toList());
        } else {
          _awaitRetirement(_leases);
          await _retryFailedReleases();
        }
      } finally {
        if (generation == _generation) _sourceChanging = false;
      }
    });
  }

  Future<void> _control(Future<void> Function() operation) {
    if (_disposed) return Future.value();
    final generation = _generation;
    return _enqueue(() async {
      if (!_disposed && generation == _generation) await operation();
    });
  }

  Future<void> _setting(Future<void> Function() operation) {
    if (_disposed) return Future.value();
    return _enqueue(() async {
      if (!_disposed) await operation();
    });
  }

  @override
  Future<void> play() => _control(_engine.play);
  @override
  Future<void> pause() => _control(_engine.pause);
  @override
  Future<void> seek(Duration position) =>
      _control(() => _engine.seek(position));
  @override
  Future<void> setVolume(double volume) =>
      _setting(() => _engine.setVolume(volume));
  @override
  Future<void> setMuted(bool muted) => _setting(() => _engine.setMuted(muted));
  @override
  Future<List<AudioOutputDeviceInfo>> listAudioDevices() {
    if (_disposed) return Future.value(const []);
    return _enqueue(
      () async => _disposed ? const [] : _engine.listAudioDevices(),
    );
  }

  @override
  Future<void> setAudioDevice(String deviceId) =>
      _setting(() => _engine.setAudioDevice(deviceId));

  @override
  bool get supportsPlaybackRate =>
      _engine is PlaybackRateControl &&
      (_engine as PlaybackRateControl).supportsPlaybackRate;

  @override
  double get playbackRate =>
      supportsPlaybackRate ? (_engine as PlaybackRateControl).playbackRate : 1;

  @override
  Future<void> setPlaybackRate(double rate) {
    if (!supportsPlaybackRate) {
      return Future.error(UnsupportedError('当前播放引擎不支持倍速'));
    }
    PlaybackRates.validate(rate);
    return _setting(
      () => (_engine as PlaybackRateControl).setPlaybackRate(rate),
    );
  }

  @override
  Future<void> dispose() {
    if (_closing != null) return _closing!;
    _disposed = true;
    _generation++;
    final cancellation = _nativeDisposed
        ? Future<void>.value()
        : cancelPreparedNext();
    unawaited(cancellation.catchError((Object _) {}));
    return _closing =
        _enqueue(() async {
          // An in-flight open/load must finish first. Closing an FD before the
          // engine confirms unload can make it read an unrelated reused FD number.
          try {
            await cancellation;
          } catch (_) {
            // Disposing the engine still provides the required final unload.
          }
          if (!_nativeDisposed) {
            await _engine.dispose();
            _nativeDisposed = true;
            await _retirementSubscription?.cancel();
          }
          await _release(_leases.toList());
        }).catchError((Object error, StackTrace stack) {
          // A descriptor close may fail after native destruction succeeded.
          // Permit retry without destroying the native player a second time.
          _closing = null;
          Error.throwWithStackTrace(error, stack);
        });
  }
}
