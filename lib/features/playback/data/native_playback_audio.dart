import 'package:media_kit/media_kit.dart';

import '../../../core/network/cloud115_gateway.dart';
import '../domain/crossfade_control.dart';
import 'composite_audio_settings.dart';
import 'media_kit_playback_engine.dart';
import 'mpv_equalizer_backend.dart';
import 'mpv_replay_gain_backend.dart';
import 'playback_http_source_bridge.dart';

/// Owns native per-deck resources. A second player never shares a transport
/// lease registry or HTTP bridge with the primary player.
final class NativePlaybackAudio {
  NativePlaybackAudio({
    required this.gateway,
    required bool enableCompositeSettings,
  }) : settings = enableCompositeSettings ? CompositeAudioSettings() : null;

  final Cloud115Gateway gateway;
  final CompositeAudioSettings? settings;
  final _players = Map<MediaKitPlaybackEngine, Player>.identity();
  final _registered = Set<MediaKitPlaybackEngine>.identity();

  MediaKitPlaybackEngine createDeck() {
    final player = Player(
      configuration: const PlayerConfiguration(title: 'Tuneberth', osc: false),
    );
    final engine = MediaKitPlaybackEngine(
      player: player,
      httpSourceBridge: PlaybackHttpSourceBridge(),
      httpSessionEpoch: () => gateway.sessionEpoch,
      resolveHttpSource: (source, forceRefresh) =>
          gateway.resolvePlayback(source.trackId, forceRefresh: forceRefresh),
    );
    _players[engine] = player;
    return engine;
  }

  Future<void> configureDeck(CrossfadeDeck deck) async {
    if (deck is! MediaKitPlaybackEngine || !_players.containsKey(deck)) {
      throw StateError('Unknown native audio deck');
    }
    if (_registered.contains(deck)) return;
    final owner = settings;
    final native = _players[deck]!.platform;
    if (owner == null || native is! NativePlayer) {
      throw StateError('Native crossfade audio settings are unavailable');
    }
    await deck.initializeNativeCapabilities();
    await owner.register(
      CompositeAudioSettingsParticipant(
        id: deck,
        equalizer: deck.equalizerBackend as MpvEqualizerBackend,
        replayGain: deck.replayGainBackend as MpvReplayGainBackend,
        confirmSilent: () async {
          await deck.pause();
          await deck.setTransitionGain(0);
          if (await native.getProperty('pause') != 'yes' ||
              !deck.transitionGainConfirmed ||
              double.tryParse(await native.getProperty('volume')) != 0) {
            throw StateError('Silent native audio deck was not confirmed');
          }
        },
        pause: deck.pause,
      ),
    );
    _registered.add(deck);
  }

  Future<void> onDeckDisposed(CrossfadeDeck deck) async {
    await settings?.unregister(deck);
    _registered.remove(deck);
    _players.remove(deck);
  }

  Future<void> invalidateHttpSources() async {
    // Invoke every invalidation before awaiting so another deck cannot retain
    // an old account's lease while the first native reader finishes closing.
    final invalidations = [
      for (final deck in _players.keys.toList()) deck.invalidateHttpSources(),
    ];
    await Future.wait(invalidations);
  }

  Future<void> closeAfterInitializationFailure() async {
    Object? failure;
    StackTrace? failureStack;
    for (final deck in _players.keys.toList()) {
      try {
        await deck.dispose();
        await onDeckDisposed(deck);
      } catch (error, stack) {
        // Do not claim retirement or unregister a native owner that failed.
        failure ??= error;
        failureStack ??= stack;
      }
    }
    if (_players.isEmpty) await settings?.close();
    if (failure != null) Error.throwWithStackTrace(failure, failureStack!);
  }
}
