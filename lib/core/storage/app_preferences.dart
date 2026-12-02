import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../network/open115_config.dart';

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

  static const _keyThemeMode = 'tuneberth.theme_mode';
  static const _keyOpen115AppId = 'tuneberth.open115.app_id';
  static const _keyOpen115RootCid = 'tuneberth.open115.root_cid';
  static const _keyOpen115RootName = 'tuneberth.open115.root_name';
  static const _keyLocalFolders = 'tuneberth.local.folders';
  static const _keyVolume = 'tuneberth.playback.volume';
  static const _keyMuted = 'tuneberth.playback.muted';
  static const _keyPlaybackMode = 'tuneberth.playback.mode';
  static const _keyAudioDevice = 'tuneberth.playback.audio_device';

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

  Future<void> setOpen115AppId(String value) {
    final trimmed = value.trim();
    return _prefs.setString(
      _keyOpen115AppId,
      trimmed.isEmpty ? Open115Config.defaultAppId : trimmed,
    );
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

  Future<void> setLocalFolders(List<String> folders) {
    return _prefs.setStringList(_keyLocalFolders, folders);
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

  String get audioOutputDevice => _prefs.getString(_keyAudioDevice) ?? '';

  Future<void> setAudioOutputDevice(String deviceName) {
    return _prefs.setString(_keyAudioDevice, deviceName);
  }
}
