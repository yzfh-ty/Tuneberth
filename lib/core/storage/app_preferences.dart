import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../network/open115_config.dart';
import '../../features/playback/domain/playback_session_snapshot.dart';
import '../../features/playback/domain/crossfade_control.dart';
import '../../features/playback/domain/equalizer_settings.dart';
import '../../features/playback/domain/playback_engine.dart';
import '../../features/playback/domain/replay_gain_settings.dart';

/// Persistent application settings backed by [SharedPreferences].
class AppPreferences {
  AppPreferences._(this._prefs);

  factory AppPreferences.fromSharedPreferences(SharedPreferences prefs) {
    return AppPreferences._(prefs);
  }

  static Future<AppPreferences> load() async {
    final prefs = await SharedPreferences.getInstance();
    return AppPreferences._(prefs);
  }

  final SharedPreferences _prefs;
  String? _audioOutputDeviceFallback;
  Future<void> Function(String)? _open115AppIdWriter;

  /// Android composition routes UI settings to the sole account owner. The
  /// headless preferences instance keeps its own confirmed native writer.
  void delegateOpen115AppIdWrites(Future<void> Function(String) writer) {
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

  /// The location, pending migration and retained roots share one durable
  /// record. Invalid storage must not fall back to a new empty download store.
  String? get offlineDirectoryJson {
    final raw = _prefs.get(_keyOfflineDirectory);
    if (raw == null) return null;
    if (raw is! String || raw.isEmpty) {
      throw StateError('离线目录设置损坏，请恢复设置后重试');
    }
    return raw;
  }

  Future<void> setOfflineDirectoryJson(String value) async {
    try {
      if (!await _prefs.setString(_keyOfflineDirectory, value)) {
        throw StateError('离线目录设置未能保存');
      }
      await _prefs.reload();
      if (_prefs.get(_keyOfflineDirectory) != value) {
        throw StateError('离线目录设置未能确认');
      }
    } catch (_) {
      try {
        await _prefs.reload();
      } catch (_) {}
      rethrow;
    }
  }

  /// Absent/invalid values preserve the existing unlimited-storage behavior.
  int? get offlineStorageQuotaBytes {
    final raw = _prefs.get(_keyOfflineStorageQuota);
    return raw is int && raw > 0 ? raw : null;
  }

  Future<void> setOfflineStorageQuotaBytes(int? value) async {
    if (value != null && value <= 0) {
      throw ArgumentError.value(value, 'value', 'Must be positive or null');
    }
    try {
      final saved = value == null
          ? await _prefs.remove(_keyOfflineStorageQuota)
          : await _prefs.setInt(_keyOfflineStorageQuota, value);
      if (!saved) throw StateError('离线存储限额未能保存');
    } catch (_) {
      try {
        await _prefs.reload();
      } catch (_) {}
      rethrow;
    }
  }

  CrossfadeSettings get crossfade {
    final raw = _prefs.get(_keyCrossfade);
    return CrossfadeSettings.tryDecode(raw is String ? raw : null);
  }

  Future<void> setCrossfade(CrossfadeSettings settings) async {
    final encoded = settings.encode();
    try {
      if (!await _prefs.setString(_keyCrossfade, encoded)) {
        throw StateError('交叉淡化设置未能保存');
      }
    } catch (_) {
      // SharedPreferences updates its local cache before the platform result.
      // Restore the durable value after a rejected write before another read.
      try {
        await _prefs.reload();
      } catch (_) {}
      rethrow;
    }
  }

  ReplayGainSettings get replayGain {
    final raw = _prefs.get(_keyReplayGain);
    return ReplayGainSettings.tryDecode(raw is String ? raw : null);
  }

  Future<void> setReplayGain(ReplayGainSettings settings) async {
    try {
      if (!await _prefs.setString(_keyReplayGain, settings.encode())) {
        throw StateError('响度均衡设置未能保存');
      }
    } catch (_) {
      // The plugin updates its cache before the platform confirms the write.
      // Reconcile a rejected write before another settings screen reads it.
      try {
        await _prefs.reload();
      } catch (_) {}
      rethrow;
    }
  }

  double get playbackRate {
    final raw = _prefs.get(_keyPlaybackRate);
    if (raw is! num || !raw.isFinite) return 1;
    return raw.toDouble().clamp(PlaybackRates.minimum, PlaybackRates.maximum);
  }

  Future<void> setPlaybackRate(double value) async {
    PlaybackRates.validate(value);
    try {
      if (!await _prefs.setDouble(_keyPlaybackRate, value)) {
        throw StateError('播放倍速未能保存');
      }
    } catch (_) {
      // The legacy plugin updates its local cache before the platform write.
      // Re-read durable storage so a failed write is not reported as saved.
      try {
        await _prefs.reload();
      } catch (_) {}
      rethrow;
    }
  }

  EqualizerSettings get equalizer {
    final raw = _prefs.get(_keyEqualizer);
    return EqualizerSettings.tryDecode(raw is String ? raw : null);
  }

  Future<void> setEqualizer(EqualizerSettings settings) async {
    if (!await _prefs.setString(_keyEqualizer, settings.encode())) {
      throw StateError('Equalizer preferences could not be saved');
    }
  }

  Map<String, int> _readLyricOffsets() {
    try {
      final raw = _prefs.getString(_keyLyricOffsets);
      if (raw == null || raw.length > 512 * 1024) return {};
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

  Future<void> setLyricOffset(String trackId, Duration offset) async {
    final offsets = _readLyricOffsets()..remove(trackId);
    if (offset != Duration.zero) {
      offsets[trackId] = offset.inMilliseconds.clamp(-30000, 30000);
    }
    while (offsets.length > 2000) {
      offsets.remove(offsets.keys.first);
    }
    await _prefs.setString(_keyLyricOffsets, jsonEncode(offsets));
  }

  ThemeMode get themeMode {
    return switch (_prefs.getString(_keyThemeMode)) {
      'system' => ThemeMode.system,
      'light' => ThemeMode.light,
      'dark' => ThemeMode.dark,
      _ => ThemeMode.dark,
    };
  }

  Future<void> setThemeMode(ThemeMode mode) {
    return _prefs.setString(_keyThemeMode, mode.name);
  }

  String get open115AppId {
    final saved = (_prefs.getString(_keyOpen115AppId) ?? '').trim();
    return saved.isEmpty ? Open115Config.defaultAppId : saved;
  }

  Future<void> setOpen115AppId(String value) async {
    final trimmed = value.trim();
    final normalized = trimmed.isEmpty ? Open115Config.defaultAppId : trimmed;
    final writer = _open115AppIdWriter;
    if (writer != null) return writer(normalized);
    try {
      if (!await _prefs.setString(_keyOpen115AppId, normalized)) {
        throw StateError('115 AppID 未能保存');
      }
      await _prefs.reload();
      if (_prefs.get(_keyOpen115AppId) != normalized) {
        throw StateError('115 AppID 未能确认');
      }
    } catch (_) {
      try {
        await _prefs.reload();
      } catch (_) {}
      rethrow;
    }
  }

  String get open115RootCid {
    final saved = (_prefs.getString(_keyOpen115RootCid) ?? '').trim();
    return saved.isEmpty ? '0' : saved;
  }

  String get open115RootName {
    final saved = (_prefs.getString(_keyOpen115RootName) ?? '').trim();
    return saved.isEmpty ? '根目录' : saved;
  }

  Future<void> setOpen115Root({
    required String cid,
    required String name,
  }) async {
    final cleanCid = cid.trim().isEmpty ? '0' : cid.trim();
    final cleanName = name.trim().isEmpty ? '根目录' : name.trim();
    await _prefs.setString(_keyOpen115RootCid, cleanCid);
    await _prefs.setString(_keyOpen115RootName, cleanName);
  }

  List<String> get localFolders =>
      List<String>.unmodifiable(_prefs.getStringList(_keyLocalFolders) ?? []);

  Future<void> setLocalFolders(List<String> folders) async {
    try {
      if (!await _prefs.setStringList(_keyLocalFolders, folders)) {
        throw StateError('本地文件夹设置未能保存，请重试');
      }
    } catch (_) {
      // The plugin updates its cache before the platform confirms the write.
      // Restore the durable folders after a rejected write.
      try {
        await _prefs.reload();
      } catch (_) {}
      rethrow;
    }
  }

  double get volume => (_prefs.getDouble(_keyVolume) ?? 0.7).clamp(0.0, 1.0);

  Future<void> setVolume(double value) {
    return _prefs.setDouble(_keyVolume, value.clamp(0.0, 1.0));
  }

  bool get muted => _prefs.getBool(_keyMuted) ?? false;

  Future<void> setMuted(bool value) {
    return _prefs.setBool(_keyMuted, value);
  }

  String get playbackMode => _prefs.getString(_keyPlaybackMode) ?? 'repeatAll';

  Future<void> setPlaybackMode(String mode) {
    return _prefs.setString(_keyPlaybackMode, mode);
  }

  String get audioOutputDevice {
    final raw = _audioOutputDeviceFallback ?? _prefs.get(_keyAudioDevice);
    return raw is String ? raw.trim() : '';
  }

  Future<void> setAudioOutputDevice(String deviceName) async {
    final previous = audioOutputDevice;
    try {
      if (!await _prefs.setString(_keyAudioDevice, deviceName)) {
        throw StateError('音频输出设备设置未能保存');
      }
      _audioOutputDeviceFallback = null;
    } catch (_) {
      // SharedPreferences mutates its cache before a platform write is
      // acknowledged. Reconcile rejected writes with durable storage.
      try {
        await _prefs.reload();
        _audioOutputDeviceFallback = null;
      } catch (_) {
        // A storage outage may also reject reload. Do not expose the plugin's
        // optimistic cache as a durable choice in that case.
        _audioOutputDeviceFallback = previous;
      }
      rethrow;
    }
  }

  PlaybackSessionSnapshot? get playbackSession =>
      PlaybackSessionSnapshot.tryDecode(_prefs.getString(_keyPlaybackSession));

  Future<void> setPlaybackSession(PlaybackSessionSnapshot? snapshot) async {
    if (snapshot == null) {
      await _prefs.remove(_keyPlaybackSession);
    } else {
      await _prefs.setString(_keyPlaybackSession, snapshot.encode());
    }
  }
}
