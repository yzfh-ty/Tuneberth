/// A system interruption. Only temporary interruptions may resume playback.
final class AudioFocusInterruption {
  const AudioFocusInterruption({required this.begin, required this.canResume});

  final bool begin;
  final bool canResume;
}

/// Small, testable boundary around the platform's shared audio session.
abstract interface class AudioFocusSession {
  Stream<AudioFocusInterruption> get interruptions;
  Stream<void> get becomingNoisy;
  Future<bool> requestFocus();
  Future<void> abandonFocus();
}
