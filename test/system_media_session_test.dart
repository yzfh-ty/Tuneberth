import 'package:audio_service/audio_service.dart' as system;
import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/playback/data/audio_service_media_session.dart';
import 'package:tuneberth/features/playback/domain/playback_engine.dart';
import 'package:tuneberth/features/playback/domain/system_media_session.dart';

const _track = MusicTrack(
  id: '115:stable-id',
  sourceId: 'stable-id',
  sourceType: MusicSourceType.cloud115,
  title: 'Moonlight',
  artist: 'Luna',
  album: 'Night Sky',
  duration: Duration(minutes: 3),
  coverPath: 'C:/music/cover.png',
);

void main() {
  late AudioServiceMediaSession session;

  setUp(() => session = AudioServiceMediaSession());
  tearDown(() => session.dispose());

  test(
    'metadata and queue use stable library identities and local artwork',
    () async {
      await session.updateQueueMetadata([_track], 0);
      await session.updateMetadata(_track);
      await session.updatePlaybackState(
        PlaybackState(status: PlaybackStatus.playing, trackId: _track.id),
      );

      expect(session.mediaItem.value?.id, _track.id);
      expect(session.mediaItem.value?.title, 'Moonlight');
      expect(session.mediaItem.value?.artist, 'Luna');
      expect(session.mediaItem.value?.album, 'Night Sky');
      expect(session.mediaItem.value?.artUri, Uri.file(_track.coverPath));
      expect(session.queue.value.single.id, _track.id);
      expect(session.playbackState.value.queueIndex, 0);
    },
  );

  test(
    'states publish duration, seek timeline, errors and enabled controls',
    () async {
      await session.updateMetadata(_track);
      await session.updatePlaybackState(
        const PlaybackState(
          status: PlaybackStatus.playing,
          duration: Duration(minutes: 4),
          position: Duration(seconds: 20),
        ),
        canGoNext: true,
        canGoPrevious: true,
      );
      expect(session.mediaItem.value?.duration, const Duration(minutes: 4));
      expect(session.playbackState.value.playing, isTrue);
      expect(
        session.playbackState.value.processingState,
        system.AudioProcessingState.ready,
      );
      expect(session.playbackState.value.controls, [
        system.MediaControl.skipToPrevious,
        system.MediaControl.pause,
        system.MediaControl.skipToNext,
        system.MediaControl.stop,
      ]);
      expect(
        session.playbackState.value.systemActions,
        contains(system.MediaAction.seek),
      );
      expect(session.playbackState.value.androidCompactActionIndices, [
        0,
        1,
        2,
      ]);

      // A seek must reach the platform immediately even within the progress throttle.
      await session.updatePlaybackState(
        const PlaybackState(
          status: PlaybackStatus.playing,
          position: Duration(seconds: 90),
        ),
        canGoNext: true,
        canGoPrevious: true,
      );
      expect(
        session.playbackState.value.updatePosition,
        const Duration(seconds: 90),
      );

      await session.updatePlaybackState(
        const PlaybackState(
          status: PlaybackStatus.error,
          errorMessage: 'HTTP 403',
        ),
      );
      expect(
        session.playbackState.value.processingState,
        system.AudioProcessingState.error,
      );
      expect(session.playbackState.value.errorMessage, 'HTTP 403');
      expect(session.playbackState.value.playing, isFalse);
      expect(session.playbackState.value.controls, [
        system.MediaControl.play,
        system.MediaControl.stop,
      ]);
    },
  );

  test(
    'loading and error do not advertise seek; paused-ready remains seekable',
    () async {
      await session.updateMetadata(_track);
      for (final status in [
        PlaybackStatus.loading,
        PlaybackStatus.error,
        PlaybackStatus.idle,
      ]) {
        await session.updatePlaybackState(PlaybackState(status: status));
        expect(
          session.playbackState.value.systemActions,
          isNot(contains(system.MediaAction.seek)),
        );
      }
      for (final status in [
        PlaybackStatus.paused,
        PlaybackStatus.playing,
        PlaybackStatus.completed,
      ]) {
        await session.updatePlaybackState(PlaybackState(status: status));
        expect(
          session.playbackState.value.systemActions,
          contains(system.MediaAction.seek),
        );
      }
    },
  );

  test('every playback status maps to a system processing state', () async {
    await session.updateMetadata(_track);
    const expected = {
      PlaybackStatus.idle: system.AudioProcessingState.idle,
      PlaybackStatus.loading: system.AudioProcessingState.loading,
      PlaybackStatus.playing: system.AudioProcessingState.ready,
      PlaybackStatus.paused: system.AudioProcessingState.ready,
      PlaybackStatus.completed: system.AudioProcessingState.completed,
      PlaybackStatus.error: system.AudioProcessingState.error,
    };
    for (final entry in expected.entries) {
      await session.updatePlaybackState(PlaybackState(status: entry.key));
      expect(session.playbackState.value.processingState, entry.value);
    }
  });

  test(
    'confirmed rate bypasses progress throttle and forwards native speed',
    () async {
      var requestedRate = 1.0;
      session.bindControls(
        SystemMediaControls(
          play: () async {},
          pause: () async {},
          stop: () async {},
          next: () async {},
          previous: () async {},
          seek: (_) async {},
          skipToQueueItem: (_) async {},
          setPlaybackRate: (rate) async => requestedRate = rate,
        ),
      );
      await session.updateMetadata(_track);
      await session.updatePlaybackState(
        const PlaybackState(
          status: PlaybackStatus.playing,
          position: Duration(seconds: 30),
        ),
      );
      await session.updatePlaybackState(
        const PlaybackState(
          status: PlaybackStatus.playing,
          position: Duration(seconds: 30),
          playbackRate: 1.5,
        ),
      );
      expect(session.playbackState.value.speed, 1.5);
      expect(
        session.playbackState.value.systemActions,
        contains(system.MediaAction.setSpeed),
      );
      await session.setSpeed(2);
      expect(requestedRate, 2);
      await expectLater(session.setSpeed(double.nan), throwsArgumentError);
    },
  );

  test(
    'media buttons, notification dismissal and seek call bound controls',
    () async {
      final calls = <String>[];
      session.bindControls(
        SystemMediaControls(
          play: () async => calls.add('play'),
          pause: () async => calls.add('pause'),
          stop: () async => calls.add('stop'),
          next: () async => calls.add('next'),
          previous: () async => calls.add('previous'),
          seek: (position) async => calls.add('seek:${position.inSeconds}'),
          skipToQueueItem: (index) async => calls.add('queue:$index'),
        ),
      );
      await session.updateQueueMetadata([
        _track,
        _track.copyWith(id: 'local:2'),
      ], 0);
      await session.updateMetadata(_track);
      await session.updatePlaybackState(
        const PlaybackState(status: PlaybackStatus.paused),
        canGoNext: true,
        canGoPrevious: true,
      );
      await session.click();
      await session.pause();
      await session.skipToNext();
      await session.skipToPrevious();
      await session.seek(const Duration(seconds: 42));
      await session.skipToQueueItem(1);
      await session.skipToQueueItem(-1);
      await session.skipToQueueItem(2);
      await session.onNotificationDeleted();
      expect(calls, [
        'play',
        'pause',
        'next',
        'previous',
        'seek:42',
        'queue:1',
        'stop',
      ]);
    },
  );

  test('disabled skip controls cannot move past the queue boundary', () async {
    var skips = 0;
    session.bindControls(
      SystemMediaControls(
        play: () async {},
        pause: () async {},
        stop: () async {},
        next: () async => skips++,
        previous: () async => skips++,
        seek: (_) async {},
        skipToQueueItem: (_) async {},
      ),
    );
    await session.updateMetadata(_track);
    await session.updatePlaybackState(
      const PlaybackState(status: PlaybackStatus.playing),
    );
    await session.skipToNext();
    await session.skipToPrevious();
    expect(skips, 0);
  });

  test(
    'stop metadata clears actions and disposal detaches every command',
    () async {
      var plays = 0;
      session.bindControls(
        SystemMediaControls(
          play: () async => plays++,
          pause: () async {},
          stop: () async {},
          next: () async {},
          previous: () async {},
          seek: (_) async {},
          skipToQueueItem: (_) async {},
        ),
      );
      await session.updateMetadata(_track);
      await session.updatePlaybackState(
        const PlaybackState(status: PlaybackStatus.playing),
      );
      await session.updateMetadata(null);
      await session.updatePlaybackState(
        const PlaybackState(status: PlaybackStatus.idle),
      );
      expect(session.playbackState.value.controls, isEmpty);
      expect(session.playbackState.value.systemActions, isEmpty);
      expect(session.playbackState.value.playing, isFalse);
      await session.dispose();
      await session.play();
      await session.updateMetadata(_track);
      expect(plays, 0);
      expect(session.mediaItem.isClosed, isTrue);
      expect(session.queue.isClosed, isTrue);
      expect(session.playbackState.isClosed, isTrue);
    },
  );
}
