import 'dart:io';

import 'package:audio_service/audio_service.dart' as system;
import 'package:audio_service_platform_interface/audio_service_platform_interface.dart';
import 'package:flutter/foundation.dart' show SynchronousFuture;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/playback/data/audio_service_media_session.dart';
import 'package:tuneberth/features/playback/data/recoverable_audio_service_platform.dart';
import 'package:tuneberth/features/playback/data/system_media_session_host.dart';
import 'package:tuneberth/features/playback/domain/playback_engine.dart';
import 'package:tuneberth/features/playback/domain/system_media_health.dart';
import 'package:tuneberth/features/playback/domain/system_media_session.dart';

final class _Platform extends AudioServicePlatform {
  int configurations = 0;
  int callbackBindings = 0;
  int stops = 0;
  AudioHandlerCallbacks? callbacks;
  final items = <MediaItemMessage>[];
  final states = <PlaybackStateMessage>[];

  @override
  void setHandlerCallbacks(AudioHandlerCallbacks callbacks) {
    callbackBindings++;
    this.callbacks = callbacks;
  }

  @override
  Future<void> configure(ConfigureRequest request) {
    configurations++;
    return SynchronousFuture<void>(null);
  }

  @override
  Future<void> setMediaItem(SetMediaItemRequest request) {
    items.add(request.mediaItem);
    return SynchronousFuture<void>(null);
  }

  @override
  Future<void> setState(SetStateRequest request) {
    states.add(request.state);
    return SynchronousFuture<void>(null);
  }

  @override
  Future<void> setQueue(SetQueueRequest request) =>
      SynchronousFuture<void>(null);

  @override
  Future<void> setAndroidPlaybackInfo(SetAndroidPlaybackInfoRequest request) =>
      SynchronousFuture<void>(null);

  @override
  Future<void> stopService(StopServiceRequest request) {
    stops++;
    return SynchronousFuture<void>(null);
  }
}

Future<void> _drainUntil(bool Function() done) async {
  for (var index = 0; index < 200 && !done(); index++) {
    await Future<void>.delayed(const Duration(milliseconds: 1));
  }
  expect(done(), isTrue, reason: 'AudioService observer did not publish');
}

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'real AudioService init is single-flight and keeps one control binding',
    () async {
      final base = await Directory('tmp/validation').absolute
          .create(recursive: true);
      final scratch = await base.createTemp('system-media-init-');
      const paths = MethodChannel('plugins.flutter.io/path_provider');
      binding.defaultBinaryMessenger.setMockMethodCallHandler(
        paths,
        (_) async => scratch.path,
      );
      addTearDown(() async {
        final cache = system.AudioService.cacheManager;
        // DefaultCacheManager starts its repository and filesystem separately.
        // A cache miss only waits for the repository, while dispose does not
        // await IOFileSystem's directory creation. A local write followed by
        // removal drains both initializers before deleting their parent root.
        const guardKey = 'test-init-guard';
        final guardFile = await cache.putFile(guardKey, Uint8List(0));
        expect(await guardFile.exists(), isTrue);
        await cache.removeFile(guardKey);
        expect(await guardFile.exists(), isFalse);
        await cache.dispose();
        binding.defaultBinaryMessenger.setMockMethodCallHandler(paths, null);
        if (!scratch.absolute.path.startsWith(
          '${base.path}${Platform.pathSeparator}',
        )) {
          throw StateError('Test cache escaped its temporary root');
        }
        await scratch.delete(recursive: true);
        expect(await scratch.exists(), isFalse);
      });
      final delegate = _Platform();
      final platform = RecoverableAudioServicePlatform(
        platform: SystemMediaPlatform.windows,
        delegateFactory: (_) => delegate,
      );
      final first = AudioServiceMediaSession.initialize(platform: platform);
      final concurrent = AudioServiceMediaSession.initialize();
      expect(identical(first, concurrent), isTrue);
      final session = await first;
      final host = SystemMediaSessionHost(session: session);
      addTearDown(host.close);
      expect(await concurrent, same(session));
      expect(await AudioServiceMediaSession.initialize(), same(session));
      expect(delegate.configurations, 1);
      expect(delegate.callbackBindings, 1);
      expect(
        AudioServicePlatform.instance,
        isA<RecoverableAudioServicePlatform>(),
      );
      expect(
        session.health.status,
        SystemMediaStatus.unconfirmed,
        reason: session.health.message,
      );

      var plays = 0;
      final firstGraph = await host.acquire();
      firstGraph.bindControls(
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
      final track = MusicTrack(
        id: 'local:observer-check',
        sourceId: 'observer-check',
        sourceType: MusicSourceType.local,
        title: 'Observer check',
      );
      await firstGraph.updateQueueMetadata([track], 0);
      await firstGraph.updateMetadata(track);
      await firstGraph.updatePlaybackState(
        PlaybackState(status: PlaybackStatus.playing, trackId: track.id),
      );
      await _drainUntil(
        () =>
            delegate.items.any((item) => item.id == track.id) &&
            delegate.states.any((state) => state.playing),
      );
      await delegate.callbacks!.play(const PlayRequest());
      expect(plays, 1);
      // A plugin without an OS health probe cannot establish Windows readiness.
      expect(session.health.status, SystemMediaStatus.unconfirmed);

      await firstGraph.dispose();
      await delegate.callbacks!.play(const PlayRequest());
      expect(plays, 1);
      expect(session.health.status, isNot(SystemMediaStatus.closed));
      expect(session.mediaItem.isClosed, isFalse);
      expect(session.queue.isClosed, isFalse);
      expect(session.playbackState.isClosed, isFalse);
      expect(session.mediaItem.value, isNull);
      expect(session.queue.value, isEmpty);
      var nextGraphPlays = 0;
      final secondGraph = await host.acquire();
      secondGraph.bindControls(
        SystemMediaControls(
          play: () async => nextGraphPlays++,
          pause: () async {},
          stop: () async {},
          next: () async {},
          previous: () async {},
          seek: (_) async {},
          skipToQueueItem: (_) async {},
        ),
      );
      final nextTrack = MusicTrack(
        id: 'local:rebuilt-observer-check',
        sourceId: 'rebuilt-observer-check',
        sourceType: MusicSourceType.local,
        title: 'Rebuilt observer check',
      );
      await secondGraph.updateQueueMetadata([nextTrack], 0);
      await secondGraph.updateMetadata(nextTrack);
      await secondGraph.updatePlaybackState(
        PlaybackState(status: PlaybackStatus.playing, trackId: nextTrack.id),
      );
      await _drainUntil(
        () =>
            delegate.items.any((item) => item.id == nextTrack.id) &&
            delegate.states.last.playing,
      );
      await delegate.callbacks!.play(const PlayRequest());
      expect(nextGraphPlays, 1);
      expect(plays, 1);
      await firstGraph.updateMetadata(track);
      expect(session.mediaItem.value?.id, nextTrack.id);
      expect(await AudioServiceMediaSession.initialize(), same(session));
      expect(delegate.configurations, 1);
      expect(delegate.callbackBindings, 1);

      // Closing a still-playing handler must itself clear the native UI; a
      // caller must not need to pre-publish null/idle to make cleanup work.
      await host.close();
      await delegate.callbacks!.play(const PlayRequest());
      expect(plays, 1);
      expect(nextGraphPlays, 1);
      expect(session.health.status, SystemMediaStatus.closed);
      expect(delegate.states.last.playing, isFalse);
      expect(
        delegate.states.last.processingState,
        AudioProcessingStateMessage.idle,
      );
      expect(delegate.stops, greaterThan(0));
      expect(delegate.configurations, 1);
      expect(delegate.callbackBindings, 1);
    },
  );
}
