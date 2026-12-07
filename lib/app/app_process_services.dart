import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../core/platform/desktop_instance.dart';
import '../features/library/data/android_audio_inbox_host.dart';
import '../features/library/data/android_audio_open.dart';
import '../features/playback/data/audio_service_media_session.dart';
import '../features/playback/data/system_media_session_host.dart';
import '../features/playback/domain/system_media_session.dart';
import 'app_owner_maintenance.dart';

/// Resources whose ownership survives closing an individual player graph.
/// A graph borrows leases; only the process owner releases native services and
/// the desktop election lock after its last graph has actually drained.
final class AppProcessServices {
  AppProcessServices({
    required this._createMediaSession,
    this._createAndroidAudioOpen,
    this._createOwnerMaintenance,
    DesktopInstance? desktopInstance,
  }) : _desktop = desktopInstance;

  factory AppProcessServices.live({DesktopInstance? desktopInstance}) =>
      AppProcessServices(
        desktopInstance: desktopInstance,
        createMediaSession: () async {
          try {
            return await AudioServiceMediaSession.initialize();
          } catch (_) {
            debugPrint('系统媒体控制暂不可用，应用内播放仍可使用');
            return const UnavailableSystemMediaSession();
          }
        },
        createAndroidAudioOpen: Platform.isAndroid
            ? AndroidAudioOpen.new
            : null,
        createOwnerMaintenance: Platform.isAndroid
            ? () async => AppOwnerMaintenance.live()
            : null,
      );

  final Future<SystemMediaSession> Function() _createMediaSession;
  final AndroidAudioOpenConnection Function()? _createAndroidAudioOpen;
  final Future<AppOwnerMaintenance> Function()? _createOwnerMaintenance;
  final DesktopInstance? _desktop;
  Future<SystemMediaSessionHost>? _media;
  AndroidAudioInboxHost? _inbox;
  Future<void>? _creatingInbox;
  Future<AppOwnerMaintenance>? _creatingOwnerMaintenance;
  Future<AppOwnerMaintenance>? _ensuringOwnerMaintenance;
  AppOwnerMaintenance? _ownerMaintenance;
  Future<void>? _retryingGraphCleanup;
  Future<void>? _closing;
  bool _closedToAcquisition = false;
  final _constructions = <AppGraphConstruction>{};
  final _residents = <AppGraphResidence>{};

  /// Installed before graph-native acquisition. Even a throwing factory keeps
  /// an exact, awaitable rollback owner until all its resources confirm release.
  AppGraphConstruction retainGraphConstruction(
    Future<void> Function() rollback,
  ) {
    _checkOpen();
    if (_constructions.isNotEmpty ||
        _residents.isNotEmpty ||
        _retryingGraphCleanup != null) {
      throw StateError('上一播放器的启动资源尚未释放');
    }
    final construction = AppGraphConstruction._(this, rollback);
    _constructions.add(construction);
    return construction;
  }

  void _checkOpen() {
    if (_closedToAcquisition) throw StateError('播放器进程服务正在关闭');
  }

  Future<SystemMediaSessionLease> acquireMediaSession({
    bool activate = true,
  }) async {
    _checkOpen();
    final pending = _media ?? _initializeMedia();
    final media = await pending;
    _checkOpen();
    final lease = await media.acquire(activate: activate);
    _checkOpen();
    return lease;
  }

  Future<SystemMediaSessionHost> _initializeMedia() {
    final completion = Completer<SystemMediaSessionHost>();
    _media = completion.future;
    unawaited(() async {
      try {
        completion.complete(
          SystemMediaSessionHost(session: await _createMediaSession()),
        );
      } catch (error, stack) {
        completion.completeError(error, stack);
      }
    }());
    return completion.future;
  }

  AndroidAudioOpenConnection? acquireAndroidAudioOpen() {
    _checkOpen();
    final create = _createAndroidAudioOpen;
    if (create == null) return null;
    if (_creatingInbox != null) throw StateError('音频收件箱正在初始化');
    var inbox = _inbox;
    if (inbox == null) {
      // A native factory can synchronously reenter shutdown. Register its
      // creation first so final close cannot overlook the returned channel.
      final completion = Completer<void>();
      _creatingInbox = completion.future;
      try {
        inbox = AndroidAudioInboxHost(connection: create());
        _inbox = inbox;
      } finally {
        _creatingInbox = null;
        completion.complete();
      }
    }
    _checkOpen();
    return inbox.acquire();
  }

  /// Attach before detaching the old UI graph, retaining the same maintenance
  /// connection across every graph and explicit acquire/release retry.
  Future<AppOwnerMaintenance> ensureOwnerMaintenance() {
    try {
      _checkOpen();
      if (_createOwnerMaintenance == null) {
        throw StateError('此进程没有 Android Owner 维护连接');
      }
    } catch (error, stack) {
      return Future.error(error, stack);
    }
    final existing = _ensuringOwnerMaintenance;
    if (existing != null) return existing;
    final completion = Completer<AppOwnerMaintenance>();
    _ensuringOwnerMaintenance = completion.future;
    unawaited(() async {
      try {
        final owner =
            _ownerMaintenance ??
            await (_creatingOwnerMaintenance ?? _initializeOwnerMaintenance());
        _checkOpen();
        await owner.ensureConnected();
        _checkOpen();
        completion.complete(owner);
      } catch (error, stack) {
        completion.completeError(error, stack);
      } finally {
        if (identical(_ensuringOwnerMaintenance, completion.future)) {
          _ensuringOwnerMaintenance = null;
        }
      }
    }());
    return completion.future;
  }

  Future<AppOwnerMaintenance> _initializeOwnerMaintenance() {
    final completion = Completer<AppOwnerMaintenance>();
    _creatingOwnerMaintenance = completion.future;
    unawaited(() async {
      try {
        final owner = await _createOwnerMaintenance!();
        _ownerMaintenance = owner;
        if (_closedToAcquisition) owner.stopAdmission();
        completion.complete(owner);
      } catch (error, stack) {
        completion.completeError(error, stack);
      }
    }());
    return completion.future;
  }

  void attachDesktop(DesktopOpenRequest handler) {
    _checkOpen();
    _desktop?.attach(handler);
  }

  Future<void> stopDesktopRequests() =>
      _desktop?.stopAcceptingAndDrain() ?? Future<void>.value();

  /// Retry only the exact rollback retained by an already failed builder.
  /// This does not retire a resident graph, revoke maintenance, or close the
  /// process media/inbox/desktop owners. A builder still acquiring resources
  /// must finish itself; cleanup is never permission to interrupt it.
  Future<void> retryFailedGraphCleanup() {
    try {
      _checkOpen();
      final existing = _retryingGraphCleanup;
      if (existing != null) return existing;
      if (_constructions.any((item) => !item._finishedBuilding.isCompleted)) {
        throw StateError('播放器仍在构造，不能重试失败资源清理');
      }
    } catch (error, stack) {
      return Future.error(error, stack);
    }
    final completion = Completer<void>();
    _retryingGraphCleanup = completion.future;
    completion.future.ignore();
    final constructions = _constructions.toList();
    unawaited(() async {
      try {
        for (final construction in constructions) {
          await construction.rollback();
        }
        _checkOpen();
        completion.complete();
      } catch (error, stack) {
        completion.completeError(error, stack);
      } finally {
        if (identical(_retryingGraphCleanup, completion.future)) {
          _retryingGraphCleanup = null;
        }
      }
    }());
    return completion.future;
  }

  /// Call only after graph/native-player cleanup has been confirmed. Failed
  /// service cleanup retains the desktop lock; another graph cannot acquire.
  Future<void> close() {
    final existing = _closing;
    if (existing != null) return existing;
    _closedToAcquisition = true;
    _ownerMaintenance?.stopAdmission();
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
    await stopDesktopRequests();
    // A retry can already own the retained rollback. Settle that same attempt
    // before final shutdown explicitly retries any still-unconfirmed cleanup.
    await _retryingGraphCleanup?.catchError((Object _) {});
    for (final construction in _constructions.toList()) {
      await construction._rollbackAfterConstruction();
    }
    for (final resident in _residents.toList()) {
      await resident._close();
    }
    AppOwnerMaintenance? maintenance = _ownerMaintenance;
    try {
      maintenance ??= await _creatingOwnerMaintenance;
    } catch (_) {
      // A throwing factory has not transferred a connection to this owner.
    }
    await maintenance?.close();
    // Await initialization already accepted before close, without initializing
    // either optional service solely for shutdown.
    SystemMediaSessionHost? media;
    try {
      media = await _media;
    } catch (_) {
      // A factory that throws has not transferred a session to this owner.
      // Keep its failed result during acquisition, but do not let it prevent
      // releasing unrelated process resources at final shutdown.
    }
    await _creatingInbox;
    await _inbox?.close();
    await media?.close();
    await _desktop?.close();
  }
}

final class AppGraphConstruction {
  AppGraphConstruction._(this._process, this._rollback);
  final AppProcessServices _process;
  final Future<void> Function() _rollback;
  Future<void>? _rollingBack;
  final _finishedBuilding = Completer<void>();
  bool _complete = false;

  void complete() {
    if (_rollingBack != null || _complete) throw StateError('播放器构建已结束');
    _process._checkOpen();
    _complete = true;
    _process._constructions.remove(this);
    _finishedBuilding.complete();
  }

  /// A prepared graph is not yet owned by the active runtime. Keep its exact
  /// native retirement in the process until close is positively confirmed.
  AppGraphResidence completeRetained(Future<void> Function() retire) {
    if (_rollingBack != null || _complete) throw StateError('播放器构建已结束');
    _process._checkOpen();
    final resident = AppGraphResidence._(_process, retire);
    _process._residents.add(resident);
    complete();
    return resident;
  }

  Future<void> _rollbackAfterConstruction() async {
    // The builder must stop acquiring before final process cleanup starts.
    await _finishedBuilding.future;
    await rollback();
  }

  Future<void> rollback() {
    if (_complete) return Future.value();
    final existing = _rollingBack;
    if (existing != null) return existing;
    if (!_finishedBuilding.isCompleted) _finishedBuilding.complete();
    final completion = Completer<void>();
    _rollingBack = completion.future;
    unawaited(() async {
      try {
        await _rollback();
        _complete = true;
        _process._constructions.remove(this);
        completion.complete();
      } catch (error, stack) {
        _rollingBack = null;
        completion.completeError(error, stack);
      }
    }());
    return completion.future;
  }
}

final class AppGraphResidence {
  AppGraphResidence._(this._process, this._retire);
  final AppProcessServices _process;
  Future<void> Function() _retire;
  bool _transferred = false;
  bool _closing = false;
  bool _released = false;

  /// A candidate and its activated graph occupy the same process reservation.
  /// Transfer happens synchronously before public graph admission opens.
  void transferRetirement(Future<void> Function() retire) {
    _process._checkOpen();
    if (_transferred || _closing || _released) {
      throw StateError('播放器资源所有权不能再次转移');
    }
    _retire = retire;
    _transferred = true;
  }

  void release() {
    _released = true;
    _process._residents.remove(this);
  }

  Future<void> _close() async {
    _closing = true;
    await _retire();
    release();
  }
}
