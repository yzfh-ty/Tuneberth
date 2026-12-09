import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../network/open115_config.dart';
import '../../features/playback/domain/playback_session_snapshot.dart';
import '../../features/playback/domain/crossfade_control.dart';
import '../../features/playback/domain/equalizer_settings.dart';
import '../../features/playback/domain/playback_engine.dart';
import '../../features/playback/domain/replay_gain_settings.dart';
import 'app_preferences_snapshot.dart';

/// Persistent application settings backed by [SharedPreferences].
class AppPreferences {
  AppPreferences._(this._prefs, {this._writeAdmission})
    : _access = _sharedAccess[_prefs] ??= _PreferenceAccess();

  factory AppPreferences.fromSharedPreferences(SharedPreferences prefs) {
    return AppPreferences._(prefs);
  }

  static Future<AppPreferences> load() async {
    final prefs = await SharedPreferences.getInstance();
    return AppPreferences._(prefs);
  }

  final SharedPreferences _prefs;
  final void Function()? _writeAdmission;

  /// A graph-facing view shares the durable queue/cache, while stale UI
  /// references cannot start a write once that graph retires. Internal accepted
  /// controller work keeps the original writer until its actual drain finishes.
  AppPreferences withWriteAdmission(void Function() requireWritable) {
    final view = AppPreferences._(
      _prefs,
      writeAdmission: () {
        _writeAdmission?.call();
        requireWritable();
      },
    );
    view._open115AppIdWriter = _open115AppIdWriter;
    return view;
  }

  Future<T> _serializedWrite<T>(Future<T> Function() action) {
    try {
      _writeAdmission?.call();
    } catch (error, stack) {
      return Future<T>.error(error, stack);
    }
    // Check when the operation is accepted, not after its queue wait. A write
    // admitted before retirement still owns its final durable acknowledgement.
    return _serialized(action);
  }

  Future<void> drainAcceptedWrites() => _serialized(() async {});
  // Wrappers of the same optimistic platform cache share serialization and
  // failure fallback, so read-modify-write updates cannot overtake one another.
  static final _sharedAccess = Expando<_PreferenceAccess>();
  final _PreferenceAccess _access;
  Future<void> Function(String)? _open115AppIdWriter;

  Object? _read(String key) => _access.fallbacks.containsKey(key)
      ? _access.fallbacks[key]
      : _prefs.get(key);

  Future<void> _reload() async {
    await _prefs.reload();
    _access.fallbacks.clear();
  }

  Future<T> _serialized<T>(
    Future<T> Function() action,
  ) => _access.run(() async {
    // An unavailable reload after a failed write leaves the commit uncertain.
    // Recover before any later read-modify-write; never replay a failed write.
    if (_access.fallbacks.isNotEmpty) await _reload();
    return action();
  });

  Future<void> _writeConfirmed(String key, Object? value) async {
    final previous = _read(key);
    try {
      final bool saved;
      if (value == null) {
        saved = await _prefs.remove(key);
      } else if (value is bool) {
        saved = await _prefs.setBool(key, value);
      } else if (value is int) {
        saved = await _prefs.setInt(key, value);
      } else if (value is double) {
        saved = await _prefs.setDouble(key, value);
      } else if (value is String) {
        saved = await _prefs.setString(key, value);
      } else if (value is List<String>) {
        saved = await _prefs.setStringList(key, value);
      } else {
        throw ArgumentError('Unsupported preference value');
      }
      if (!saved) throw StateError(_writeFailureMessage(key));
      await _reload();
      final actual = _read(key);
      final matches = value is List<String>
          ? actual is List && listEquals(actual, value)
          : value is double
          ? actual is double && actual == value
          : value is int
          ? actual is int && actual == value
          : actual == value;
      if (!matches) throw StateError('设置未能确认，请重试');
    } catch (_) {
      try {
        await _reload();
      } catch (_) {
        // Readers keep the prior value rather than the plugin's optimistic
        // cache. A later write/export must confirm storage is readable again.
        _access.fallbacks[key] = previous;
      }
      rethrow;
    }
  }

  Future<void> _set(String key, Object? value) =>
      _serializedWrite(() => _writeConfirmed(key, value));

  static String _writeFailureMessage(String key) => switch (key) {
    _keyLocalFolders => '本地文件夹设置未能保存，请重试',
    _keyAudioDevice => '音频输出设备设置未能保存',
    _keyOfflineDirectory => '离线目录设置未能保存',
    _keyOfflineStorageQuota => '离线存储限额未能保存',
    _keyCrossfade => '交叉淡化设置未能保存',
    _keyReplayGain => '响度均衡设置未能保存',
    _keyPlaybackRate => '播放倍速未能保存',
    _keyEqualizer => 'Equalizer preferences could not be saved',
    _keyOpen115AppId => '115 AppID 未能保存',
    _keyCloseToTray => '桌面后台播放设置未能保存，请重试',
    _ => '设置未能保存，请重试',
  };

  /// Captures a portable whitelist from durable storage. Earlier writes drain
  /// first and later writes wait behind this capture. Other engines must not
  /// write this whitelist; account and download settings are excluded.
  Future<AppPreferencesSnapshot> exportSnapshot() =>
      withExportSnapshot((snapshot) async => snapshot);

  /// Holds the shared preference queue until [capture] finishes, so a database
  /// snapshot read inside it has a common durable point with these settings.
  /// The callback must not await another queued preference operation. Android's
  /// account owner only writes excluded keys and need not stop downloading.
  Future<T> withExportSnapshot<T>(
    Future<T> Function(AppPreferencesSnapshot snapshot) capture,
  ) => _serialized(() async {
    await _reload();
    return capture(_snapshot());
  });

  AppPreferencesSnapshot _snapshot() => AppPreferencesSnapshot(
    themeMode: themeMode,
    volume: volume,
    muted: muted,
    playbackMode: playbackMode,
    playbackRate: playbackRate,
    equalizer: equalizer,
    replayGain: replayGain,
    crossfade: crossfade,
    lyricOffsetsMs: _readLyricOffsets(),
    playbackSession: playbackSession,
  );

  /// Reserves one shared queue slot for the restore's database CAS/commit and
  /// deterministic preference application. The callback must not await public
  /// queued preference operations; use [AppPreferencesRestoreAccess] instead.
  ///
  /// A failed multi-key application may have confirmed earlier keys. The
  /// caller's durable restore journal must retain the target and recover it
  /// before exposing ordinary application controllers or settings again.
  Future<T> withRestoreAccess<T>(
    Future<T> Function(AppPreferencesRestoreAccess access) restore,
  ) => _serializedWrite(() async {
    await _reload();
    final access = AppPreferencesRestoreAccess._(this);
    try {
      final result = await restore(access);
      await access._finish();
      return result;
    } catch (_) {
      try {
        await access._finish();
      } catch (_) {
        // Preserve the original callback/write failure while still draining an
        // accepted application before releasing the shared queue slot.
      }
      rethrow;
    }
  });

  /// Applies final values, never toggle/append/increment commands. Repeating
  /// the same journal target is safe, but no failed attempt is auto-replayed.
  Future<void> applySnapshot(AppPreferencesSnapshot snapshot) =>
      withRestoreAccess((access) => access.apply(snapshot));

  static Map<String, Object?> _restoreValues(AppPreferencesSnapshot snapshot) {
    try {
      bool validIdentity(String id) =>
          id.isNotEmpty &&
          id.length <= 512 &&
          utf8.decode(utf8.encode(id)) == id;
      if (!snapshot.volume.isFinite ||
          snapshot.volume < 0 ||
          snapshot.volume > 1 ||
          !_playbackModes.contains(snapshot.playbackMode)) {
        throw const FormatException();
      }
      PlaybackRates.validate(snapshot.playbackRate);
      snapshot.crossfade.validate();
      final offsets = snapshot.lyricOffsetsMs;
      if (offsets.length > 2000 ||
          offsets.entries.any(
            (entry) =>
                !validIdentity(entry.key) ||
                entry.value < -30000 ||
                entry.value > 30000,
          )) {
        throw const FormatException();
      }
      final encodedOffsets = jsonEncode(offsets);
      // The existing getter bounds UTF-16 code units; enforce both this and
      // encoded bytes before writing so a valid target cannot be truncated.
      if (encodedOffsets.length > 512 * 1024 ||
          utf8.encode(encodedOffsets).length > 512 * 1024) {
        throw const FormatException();
      }
      final session = snapshot.playbackSession;
      if (session != null &&
          (session.queueIds.length > 10000 ||
              session.nextUpIds.length > 10000 ||
              (session.shuffle?.historyIds.length ?? 0) > 10000 ||
              (session.shuffle?.remainingIds.length ?? 0) > 10000 ||
              !session.queueIds.every(validIdentity) ||
              !session.nextUpIds.every(validIdentity) ||
              !(session.shuffle?.historyIds.every(validIdentity) ?? true) ||
              !(session.shuffle?.remainingIds.every(validIdentity) ?? true))) {
        throw const FormatException();
      }
      final encodedSession = session?.encode();
      if (session != null) {
        if (PlaybackSessionSnapshot.tryDecode(encodedSession) == null) {
          throw const FormatException();
        }
      }
      return {
        _keyThemeMode: snapshot.themeMode.name,
        _keyVolume: snapshot.volume,
        _keyMuted: snapshot.muted,
        _keyPlaybackMode: snapshot.playbackMode,
        _keyPlaybackRate: snapshot.playbackRate,
        _keyEqualizer: snapshot.equalizer.encode(),
        _keyReplayGain: snapshot.replayGain.encode(),
        _keyCrossfade: snapshot.crossfade.encode(),
        _keyLyricOffsets: encodedOffsets,
        _keyPlaybackSession: encodedSession,
      };
    } on FormatException {
      throw const AppPreferencesRestoreException('备份设置无效，未写入设置');
    } on ArgumentError {
      throw const AppPreferencesRestoreException('备份设置无效，未写入设置');
    }
  }

  Future<void> _applySnapshotValues(Map<String, Object?> values) async {
    try {
      if (_access.fallbacks.isNotEmpty) await _reload();
      for (final entry in values.entries) {
        await _writeConfirmed(entry.key, entry.value);
      }
    } catch (_) {
      throw const AppPreferencesRestoreException('备份设置未能全部确认，请重试恢复');
    }
  }

  /// Android composition routes UI settings to the sole account owner. The
  /// headless preferences instance keeps its own confirmed native writer.
  void delegateOpen115AppIdWrites(Future<void> Function(String) writer) {
    _writeAdmission?.call();
    _open115AppIdWriter = writer;
  }

  static const _keyThemeMode = 'tuneberth.theme_mode';
  static const _keyOpen115AppId = 'tuneberth.open115.app_id';
  static const _keyOpen115RootCid = 'tuneberth.open115.root_cid';
  static const _keyOpen115RootName = 'tuneberth.open115.root_name';
  static const _keyLocalFolders = 'tuneberth.local.folders';
  static const _keyVolume = 'tuneberth.playback.volume';
  static const _keyMuted = 'tuneberth.playback.muted';
  static const _keyPlaybackMode = 'tuneberth.playback.mode';
  static const _keyAudioDevice = 'tuneberth.playback.audio_device';
  static const _keyPlaybackSession = 'tuneberth.playback.session';
  static const _keyLyricOffsets = 'tuneberth.playback.lyric_offsets';
  static const _keyEqualizer = 'tuneberth.playback.equalizer';
  static const _keyPlaybackRate = 'tuneberth.playback.rate';
  static const _keyReplayGain = 'tuneberth.playback.replay_gain';
  static const _keyCrossfade = 'tuneberth.playback.crossfade';
  static const _keyOfflineStorageQuota =
      'tuneberth.offline.storage_quota_bytes';
  static const _keyOfflineDirectory = 'tuneberth.offline.directory';
  static const _keyCloseToTray = 'tuneberth.desktop.close_to_tray';

  /// A machine-specific window policy, intentionally excluded from portable
  /// backup snapshots. Its effect also requires a currently available tray.
  bool get closeToTray => _read(_keyCloseToTray) == true;

  Future<void> setCloseToTray(bool value) => _set(_keyCloseToTray, value);

  /// The location, pending migration and retained roots share one durable
  /// record. Invalid storage must not fall back to a new empty download store.
  String? get offlineDirectoryJson {
    final raw = _read(_keyOfflineDirectory);
    if (raw == null) return null;
    if (raw is! String || raw.isEmpty) {
      throw StateError('离线目录设置损坏，请恢复设置后重试');
    }
    return raw;
  }

  Future<void> setOfflineDirectoryJson(String value) =>
      _set(_keyOfflineDirectory, value);

  /// Absent/invalid values preserve the existing unlimited-storage behavior.
  int? get offlineStorageQuotaBytes {
    final raw = _read(_keyOfflineStorageQuota);
    return raw is int && raw > 0 ? raw : null;
  }

  Future<void> setOfflineStorageQuotaBytes(int? value) async {
    if (value != null && value <= 0) {
      throw ArgumentError.value(value, 'value', 'Must be positive or null');
    }
    await _set(_keyOfflineStorageQuota, value);
  }

  CrossfadeSettings get crossfade {
    final raw = _read(_keyCrossfade);
    return CrossfadeSettings.tryDecode(raw is String ? raw : null);
  }

  Future<void> setCrossfade(CrossfadeSettings settings) async =>
      _set(_keyCrossfade, settings.encode());

  ReplayGainSettings get replayGain {
    final raw = _read(_keyReplayGain);
    return ReplayGainSettings.tryDecode(raw is String ? raw : null);
  }

  Future<void> setReplayGain(ReplayGainSettings settings) async =>
      _set(_keyReplayGain, settings.encode());

  double get playbackRate {
    final raw = _read(_keyPlaybackRate);
    if (raw is! num || !raw.isFinite) return 1;
    return raw.toDouble().clamp(PlaybackRates.minimum, PlaybackRates.maximum);
  }

  Future<void> setPlaybackRate(double value) async {
    PlaybackRates.validate(value);
    await _set(_keyPlaybackRate, value);
  }

  EqualizerSettings get equalizer {
    final raw = _read(_keyEqualizer);
    return EqualizerSettings.tryDecode(raw is String ? raw : null);
  }

  Future<void> setEqualizer(EqualizerSettings settings) async =>
      _set(_keyEqualizer, settings.encode());

  Map<String, int> _readLyricOffsets() {
    try {
      final raw = _read(_keyLyricOffsets);
      if (raw is! String || raw.length > 512 * 1024) return {};
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return {};
      return {
        for (final entry in decoded.entries.take(2000))
          if (entry.key is String && entry.value is int)
            entry.key as String: (entry.value as int).clamp(-30000, 30000),
      };
    } catch (_) {
      return {};
    }
  }

  Duration lyricOffsetFor(String trackId) =>
      Duration(milliseconds: _readLyricOffsets()[trackId] ?? 0);

  Future<void> setLyricOffset(String trackId, Duration offset) =>
      _serializedWrite(() async {
        final offsets = _readLyricOffsets()..remove(trackId);
        if (offset != Duration.zero) {
          offsets[trackId] = offset.inMilliseconds.clamp(-30000, 30000);
        }
        while (offsets.length > 2000) {
          offsets.remove(offsets.keys.first);
        }
        await _writeConfirmed(_keyLyricOffsets, jsonEncode(offsets));
      });

  ThemeMode get themeMode {
    return switch (_read(_keyThemeMode)) {
      'system' => ThemeMode.system,
      'light' => ThemeMode.light,
      'dark' => ThemeMode.dark,
      _ => ThemeMode.dark,
    };
  }

  Future<void> setThemeMode(ThemeMode mode) {
    return _set(_keyThemeMode, mode.name);
  }

  String get open115AppId {
    final raw = _read(_keyOpen115AppId);
    final saved = raw is String ? raw.trim() : '';
    return saved.isEmpty ? Open115Config.defaultAppId : saved;
  }

  Future<void> setOpen115AppId(String value) async {
    _writeAdmission?.call();
    final trimmed = value.trim();
    final normalized = trimmed.isEmpty ? Open115Config.defaultAppId : trimmed;
    final writer = _open115AppIdWriter;
    // Owner directives fence subsequent RPCs synchronously when invoked.
    // Do not defer that authority barrier behind unrelated settings writes.
    if (writer != null) return writer(normalized);
    await _set(_keyOpen115AppId, normalized);
  }

  String get open115RootCid {
    final raw = _read(_keyOpen115RootCid);
    final saved = raw is String ? raw.trim() : '';
    return saved.isEmpty ? '0' : saved;
  }

  String get open115RootName {
    final raw = _read(_keyOpen115RootName);
    final saved = raw is String ? raw.trim() : '';
    return saved.isEmpty ? '根目录' : saved;
  }

  Future<void> setOpen115Root({
    required String cid,
    required String name,
  }) async {
    final cleanCid = cid.trim().isEmpty ? '0' : cid.trim();
    final cleanName = name.trim().isEmpty ? '根目录' : name.trim();
    await _serializedWrite(() async {
      await _writeConfirmed(_keyOpen115RootCid, cleanCid);
      await _writeConfirmed(_keyOpen115RootName, cleanName);
    });
  }

  List<String> get localFolders {
    final raw = _read(_keyLocalFolders);
    return raw is List && raw.every((item) => item is String)
        ? List<String>.unmodifiable(raw.cast<String>())
        : const [];
  }

  Future<void> setLocalFolders(List<String> folders) =>
      _set(_keyLocalFolders, List<String>.unmodifiable(folders));

  double get volume {
    final raw = _read(_keyVolume);
    return raw is num && raw.isFinite ? raw.toDouble().clamp(0.0, 1.0) : 0.7;
  }

  Future<void> setVolume(double value) async {
    if (!value.isFinite) throw ArgumentError.value(value, 'value');
    await _set(_keyVolume, value.clamp(0.0, 1.0));
  }

  bool get muted => _read(_keyMuted) == true;

  Future<void> setMuted(bool value) {
    return _set(_keyMuted, value);
  }

  static const _playbackModes = {
    'sequence',
    'repeatAll',
    'repeatOne',
    'shuffle',
    'shuffleOnce',
    'shuffleRepeatOne',
  };
  String get playbackMode {
    final raw = _read(_keyPlaybackMode);
    return raw is String && _playbackModes.contains(raw) ? raw : 'repeatAll';
  }

  Future<void> setPlaybackMode(String mode) async {
    if (!_playbackModes.contains(mode)) throw ArgumentError.value(mode, 'mode');
    await _set(_keyPlaybackMode, mode);
  }

  String get audioOutputDevice {
    final raw = _read(_keyAudioDevice);
    return raw is String ? raw.trim() : '';
  }

  Future<void> setAudioOutputDevice(String deviceName) =>
      _set(_keyAudioDevice, deviceName);

  PlaybackSessionSnapshot? get playbackSession {
    final raw = _read(_keyPlaybackSession);
    return PlaybackSessionSnapshot.tryDecode(raw is String ? raw : null);
  }

  Future<void> setPlaybackSession(PlaybackSessionSnapshot? snapshot) =>
      _set(_keyPlaybackSession, snapshot?.encode());

  /// Moves durable playback metadata when a restored song is attached to a
  /// current library identity. One serialized read/modify/write preserves
  /// unrelated queue entries and offsets.
  Future<void> remapTrackIdentities(Map<String, String> identities) =>
      _serializedWrite(() async {
        if (identities.isEmpty) return;
        for (final entry in identities.entries) {
          if (entry.key.isEmpty ||
              entry.key.length > 512 ||
              entry.value.isEmpty ||
              entry.value.length > 512) {
            throw ArgumentError('Invalid track identity migration');
          }
        }
        String remap(String id) => identities[id] ?? id;
        final oldSession = playbackSession;
        final oldOffsetsRaw = _read(_keyLyricOffsets);
        final offsets = _readLyricOffsets();
        final migratedOffsets = <String, int>{};
        // Keep offsets already stored under a surviving destination identity
        // before considering values moved from restored identities.
        for (final entry in offsets.entries) {
          if (!identities.containsKey(entry.key)) {
            migratedOffsets[entry.key] = entry.value;
          }
        }
        for (final entry in offsets.entries) {
          if (identities.containsKey(entry.key)) {
            migratedOffsets.putIfAbsent(remap(entry.key), () => entry.value);
          }
        }
        if (migratedOffsets.length > 2000) {
          throw StateError('歌词偏移超过支持的数量，未更改播放信息');
        }
        final migratedSession = oldSession?.remapIdentities({
          for (final id in oldSession.queueIds) id: remap(id),
        });
        final oldSessionRaw = _read(_keyPlaybackSession);
        await _writeConfirmed(_keyLyricOffsets, jsonEncode(migratedOffsets));
        try {
          await _writeConfirmed(_keyPlaybackSession, migratedSession?.encode());
        } catch (_) {
          // Best-effort compensation: preserve the original saved queue when
          // the second confirmed preference write fails.
          try {
            await _writeConfirmed(_keyLyricOffsets, oldOffsetsRaw);
          } catch (_) {}
          try {
            await _writeConfirmed(_keyPlaybackSession, oldSessionRaw);
          } catch (_) {}
          rethrow;
        }
      });
}

/// A short-lived capability valid only inside `withRestoreAccess`. One target
/// is accepted per lease. Application is drained before the shared preference
/// queue is released, including when the caller does not await its Future.
final class AppPreferencesRestoreAccess {
  AppPreferencesRestoreAccess._(this._preferences);

  final AppPreferences _preferences;
  bool _active = true;
  bool _applying = false;
  bool _failed = false;
  Future<void>? _application;

  void _requireActive() {
    if (!_active) {
      throw const AppPreferencesRestoreException('恢复设置访问已结束，请重新开始恢复');
    }
  }

  /// Logical settings after the lease's durable reload or completed apply.
  /// Does not expose the platform cache while a write is still optimistic.
  AppPreferencesSnapshot snapshot() {
    _requireActive();
    if (_applying) {
      throw const AppPreferencesRestoreException('恢复设置仍在写入，请等待完成');
    }
    if (_failed) {
      throw const AppPreferencesRestoreException('备份设置尚未完整恢复，请重试恢复');
    }
    return _preferences._snapshot();
  }

  Future<void> apply(AppPreferencesSnapshot snapshot) {
    _requireActive();
    if (_applying || _application != null) {
      throw const AppPreferencesRestoreException('本次恢复已接受设置，请等待完成');
    }
    _applying = true;
    final application = Future<void>.sync(() {
      final values = AppPreferences._restoreValues(snapshot);
      return _preferences._applySnapshotValues(values);
    });
    _application = application;
    // Attach an error observer immediately: a callback that returns before
    // awaiting this Future must not leak an uncaught asynchronous error.
    unawaited(
      application.then<void>(
        (_) => _applying = false,
        onError: (Object _) {
          _applying = false;
          _failed = true;
        },
      ),
    );
    return application;
  }

  Future<void> _finish() async {
    _active = false;
    await _application;
  }
}

final class AppPreferencesRestoreException implements Exception {
  const AppPreferencesRestoreException(this.message);

  final String message;

  @override
  String toString() => message;
}

final class _PreferenceAccess {
  Future<void>? _tail;
  final fallbacks = <String, Object?>{};

  Future<T> run<T>(Future<T> Function() action) {
    final previous = _tail;
    // Reserve the slot before invoking action, including synchronous reentry.
    final settled = Completer<void>();
    _tail = settled.future;
    final result = previous == null
        ? Future<T>.sync(action)
        : previous.then((_) => action());
    // Failure belongs to its original caller, not to subsequent operations.
    // Release a settled tail too: an idle cache may next be used from another
    // async zone (e.g. a UI callback following initialization in runAsync).
    void release() {
      if (identical(_tail, settled.future)) _tail = null;
      settled.complete();
    }

    unawaited(
      result.then<void>((_) => release(), onError: (Object _) => release()),
    );
    return result;
  }
}
