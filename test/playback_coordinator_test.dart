import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:tuneberth/core/auth/auth_session.dart';
import 'package:tuneberth/core/auth/auth_tokens.dart';
import 'package:tuneberth/core/auth/token_store.dart';
import 'package:tuneberth/core/network/open115_client.dart';
import 'package:tuneberth/core/network/open115_gateway.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/playback/domain/playback_engine.dart';
import 'package:tuneberth/features/playback/domain/playback_source.dart';
import 'package:tuneberth/features/playback/presentation/playback_coordinator.dart';

class _FakePlaybackEngine implements PlaybackEngine {
  final _controller = StreamController<PlaybackState>.broadcast();
  final List<PlaybackSource> loadedSources = [];
  final List<Duration> loadPositions = [];
  PlaybackState currentState = const PlaybackState(status: PlaybackStatus.idle);

  void emit(PlaybackState state) {
    currentState = state;
    _controller.add(state);
  }

  @override
  Stream<PlaybackState> get states => _controller.stream;

  @override
  Future<void> load(
    PlaybackSource source, {
    Duration position = Duration.zero,
  }) async {
    loadedSources.add(source);
    loadPositions.add(position);
    emit(
      PlaybackState(
        status: PlaybackStatus.paused,
        trackId: source.trackId,
        position: position,
        duration: const Duration(minutes: 3),
      ),
    );
  }

  @override
  Future<void> play() async {
    emit(currentState.copyWith(status: PlaybackStatus.playing));
  }

  @override
  Future<void> pause() async {
    emit(currentState.copyWith(status: PlaybackStatus.paused));
  }

  @override
  Future<void> seek(Duration position) async {
    emit(currentState.copyWith(position: position));
  }

  @override
  Future<void> stop() async {
    emit(const PlaybackState(status: PlaybackStatus.idle));
  }

  @override
  Future<void> setVolume(double volume) async {}

  @override
  Future<void> setMuted(bool muted) async {}

  @override
  Future<List<AudioOutputDeviceInfo>> listAudioDevices() async => const [
    AudioOutputDeviceInfo(id: 'auto', label: '默认设备'),
  ];

  @override
  Future<void> setAudioDevice(String deviceId) async {}

  @override
  Future<void> dispose() => _controller.close();
}

void main() {
  test('PlaybackCoordinator guards rapid track switches and auto-recovers expired 115 URLs', () async {
    var downUrlCount = 0;
    final firstResolveGate = Completer<void>();

    final mockHttp = MockClient((request) async {
      if (request.url.path == '/open/user/info') {
        return http.Response(
          jsonEncode({
            'state': true,
            'code': 0,
            'data': {'user_id': 1, 'user_name': 'Tester'},
          }),
          200,
        );
      }
      if (request.url.path == '/open/ufile/downurl') {
        downUrlCount++;
        final pick = request.bodyFields['pick_code'] ?? '';
        if (pick == 'pc-slow') {
          await firstResolveGate.future;
        }
        final fid = pick == 'pc-slow' ? '1' : '2';
        return http.Response(
          jsonEncode({
            'state': true,
            'code': 0,
            'data': {
              fid: {
                'file_name': 'song-$fid.flac',
                'file_size': 1000,
                'pick_code': pick,
                'url': {
                  'url': 'https://cdn.115.com/song-$fid-attempt-$downUrlCount',
                },
              },
            },
          }),
          200,
        );
      }
      return http.Response('not found', 404);
    });

    final client = Open115Client(
      httpClient: mockHttp,
      minRequestInterval: Duration.zero,
    );
    final session = AuthSession(
      tokenStore: InMemoryTokenStore(
        const AuthTokens(accessToken: 'acc', refreshToken: 'ref'),
      ),
      client: client,
    );
    await session.restore();

    final gateway = Open115Gateway(authSession: session, client: client);
    final engine = _FakePlaybackEngine();
    final coordinator = PlaybackCoordinator(
      engine: engine,
      cloudGateway: gateway,
    );
    addTearDown(() async {
      coordinator.dispose();
      await engine.dispose();
    });

    const trackSlow = MusicTrack(
      id: '115:1',
      sourceId: '1',
      sourceType: MusicSourceType.cloud115,
      title: 'Track One',
      pickCode: 'pc-slow',
    );
    const trackFast = MusicTrack(
      id: '115:2',
      sourceId: '2',
      sourceType: MusicSourceType.cloud115,
      title: 'Track Two',
      pickCode: 'pc-fast',
      lyrics: '[00:05.00]First line\n[00:15.00]Second line',
    );

    // Start Track One (slow), immediately switch to Track Two.
    final slowFuture = coordinator.playQueue([
      trackSlow,
      trackFast,
    ], startIndex: 0);
    await coordinator.playQueueIndex(1);
    firstResolveGate.complete();
    await slowFuture;

    expect(coordinator.currentTrack?.id, '115:2');
    expect(engine.loadedSources.length, 1);
    expect(engine.loadedSources.single.trackId, '115:2');
    expect(coordinator.isPlaying, isTrue);

    // Advance position and verify lyric sync.
    engine.emit(
      engine.currentState.copyWith(position: const Duration(seconds: 16)),
    );
    await Future<void>.delayed(Duration.zero);
    expect(coordinator.activeLyricIndex, 1);

    // Simulate short-lived URL expiration error -> coordinator must refresh URL and resume at 16s.
    engine.emit(
      engine.currentState.copyWith(
        status: PlaybackStatus.error,
        errorMessage: 'HTTP 403',
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 50));

    expect(engine.loadedSources.length, 2);
    expect(engine.loadPositions.last, const Duration(seconds: 16));
    expect(
      engine.loadedSources.last.uri.toString(),
      isNot(engine.loadedSources.first.uri.toString()),
    );
    expect(coordinator.isPlaying, isTrue);
  });
}
