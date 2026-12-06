import 'dart:io';

import 'package:path_provider/path_provider.dart';

import '../core/network/cloud115_gateway.dart';
import '../core/storage/app_preferences.dart';
import '../core/storage/music_database.dart';
import '../features/playback/domain/equalizer_settings.dart';
import '../features/playback/domain/playback_engine.dart';
import '../features/playback/domain/replay_gain_settings.dart';

/// Platform acquisition boundaries used by the same live/candidate builder.
/// The returned database and audio resources transfer to that graph's cleanup.
final class AppGraphEnvironment {
  const AppGraphEnvironment({
    this.loadPreferences = AppPreferences.load,
    this.openDatabase = MusicDatabase.open,
    this.supportDirectory = getApplicationSupportDirectory,
    this.createAudio,
    this.decorateGateway,
  });

  final Future<AppPreferences> Function() loadPreferences;
  final Future<MusicDatabase> Function() openDatabase;
  final Future<Directory> Function() supportDirectory;
  final Future<AppGraphAudio> Function(Cloud115Gateway gateway)? createAudio;
  final Cloud115Gateway Function(Cloud115Gateway gateway)? decorateGateway;
}

/// Native audio supplied by an embedding host. The default builder uses mpv.
/// A factory that fails before returning retains its own partial acquisitions.
final class AppGraphAudio {
  const AppGraphAudio({
    required this.engine,
    this.equalizer,
    this.replayGain,
    this.closeSettings,
    this.invalidateSources,
  });

  final PlaybackEngine engine;
  final AudioEqualizerBackend? equalizer;
  final AudioReplayGainBackend? replayGain;
  final Future<void> Function()? closeSettings;
  final Future<void> Function()? invalidateSources;
}
