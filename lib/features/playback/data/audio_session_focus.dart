import 'package:audio_session/audio_session.dart';

import '../domain/audio_focus_session.dart';

/// Android audio focus and headphone-disconnection events from audio_session.
final class AudioSessionFocus implements AudioFocusSession {
  AudioSessionFocus._(this._session);

  final AudioSession _session;

  static Future<AudioSessionFocus> create() async {
    final session = await AudioSession.instance;
    await session.configure(
      const AudioSessionConfiguration.music().copyWith(
        androidWillPauseWhenDucked: true,
      ),
    );
    return AudioSessionFocus._(session);
  }

  @override
  Stream<AudioFocusInterruption> get interruptions =>
      _session.interruptionEventStream.map(
        (event) => AudioFocusInterruption(
          begin: event.begin,
          canResume: event.type == AudioInterruptionType.pause,
        ),
      );

  @override
  Stream<void> get becomingNoisy => _session.becomingNoisyEventStream;

  @override
  Future<bool> requestFocus() => _session.setActive(true);

  @override
  Future<void> abandonFocus() async {
    await _session.setActive(false);
  }
}
