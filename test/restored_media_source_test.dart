import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tuneberth/core/backup/backup_restore_identity.dart';
import 'package:tuneberth/core/network/cloud115_gateway.dart';
import 'package:tuneberth/core/storage/app_preferences.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/playback/data/audio_service_media_session.dart';
import 'package:tuneberth/features/playback/domain/playback_engine.dart';
import 'package:tuneberth/features/playback/domain/playback_failure.dart';
import 'package:tuneberth/features/playback/domain/playback_session_snapshot.dart';
import 'package:tuneberth/features/playback/domain/playback_source.dart';
import 'package:tuneberth/features/playback/presentation/playback_coordinator.dart';
import 'package:tuneberth/shared/widgets/track_artwork.dart';

const _libraryId = '0123456789abcdef0123456789abcdef';
const _otherLibraryId = 'fedcba9876543210fedcba9876543210';
const _origin = RestoredTrackOrigin(
  libraryId: _libraryId,
  trackId: 'local:original',
  sourceType: MusicSourceType.local,
  wasLocalIdentityPinned: true,
);

final _track = MusicTrack(
  id: backupRestoredTrackId(_libraryId, _origin.trackId),
  sourceId: 'old-cloud-id',
  sourceType: MusicSourceType.unresolved,
  title: '保留的曲目',
  duration: const Duration(minutes: 3),
  filePath: '/never-authorized/audio.flac',
  coverPath: '/never-authorized/cover.jpg',
  artwork: Uri.https('never-authorized.invalid', '/cover.jpg'),
  pickCode: 'never-authorized',
  restoredFrom: _origin,
);

final class _Gateway implements Cloud115Gateway {
  final calls = <Symbol>[];

  @override
  int get sessionEpoch => 0;

  @override
  dynamic noSuchMethod(Invocation invocation) {
    calls.add(invocation.memberName);
    throw StateError('Unresolved media must not reach the gateway');
  }
}

final class _Engine implements PlaybackEngine {
  final _states = StreamController<PlaybackState>.broadcast();
  var loads = 0;
  var plays = 0;

  @override
  Stream<PlaybackState> get states => _states.stream;

  @override
  Future<void> load(
    PlaybackSource source, {
    Duration position = Duration.zero,
  }) async {
    loads++;
    throw StateError('Unresolved media must not reach the player');
  }

  @override
  Future<void> play() async {
    plays++;
  }

  @override
  Future<void> pause() async {}
  @override
  Future<void> stop() async {}
  @override
  Future<void> seek(Duration position) async {}
  @override
  Future<void> setVolume(double volume) async {}
  @override
  Future<void> setMuted(bool muted) async {}
  @override
  Future<List<AudioOutputDeviceInfo>> listAudioDevices() async => [];
  @override
  Future<void> setAudioDevice(String deviceId) async {}
  @override
  Future<void> dispose() => _states.close();
}

void main() {
  test('restored identities flatten provenance when backed up again', () {
    expect(backupTrackOrigin(_otherLibraryId, _track), _origin);
    expect(backupMappedTrackId(_otherLibraryId, _track), _track.id);
    final original = _track.copyWith(
      id: _origin.trackId,
      sourceType: MusicSourceType.local,
      localIdentityPinned: true,
      clearRestoredFrom: true,
    );
    expect(backupTrackOrigin(_libraryId, original), _origin);
    expect(backupMappedTrackId(_libraryId, original), _track.id);
    expect(backupMappedTrackId(_otherLibraryId, original), isNot(_track.id));
  });

  test(
    'origin validates strict identity and never nests an unresolved source',
    () {
      expect(RestoredTrackOrigin.decode(_origin.encode()), _origin);
      for (final value in [
        {..._origin.toJson(), 'libraryId': 'not-a-library'},
        {..._origin.toJson(), 'trackId': ''},
        {..._origin.toJson(), 'trackId': String.fromCharCode(0xd800)},
        {..._origin.toJson(), 'sourceType': 'unresolved'},
        {..._origin.toJson(), 'sourceType': 'cloud115'},
        {..._origin.toJson(), 'wasLocalIdentityPinned': 1},
        {..._origin.toJson(), 'extra': true},
      ]) {
        expect(
          () => RestoredTrackOrigin.fromJson(value),
          throwsFormatException,
        );
      }
      expect(RestoredTrackOrigin.tryDecode('damaged'), isNull);
    },
  );

  test('restored unknown formats do not imply a local media source', () {
    for (final source in [MusicSourceType.cloud115, MusicSourceType.local]) {
      final restored = _track.copyWith(
        extension: '',
        restoredFrom: RestoredTrackOrigin(
          libraryId: _libraryId,
          trackId: 'original:${source.name}',
          sourceType: source,
        ),
      );
      expect(restored.formatBadge, '未知格式');
      expect(restored.copyWith(extension: ' flac ').formatBadge, 'FLAC');
    }
  });

  test('restored queue keeps repeated selection and logical order paused without I/O', () async {
    SharedPreferences.setMockInitialValues({});
    final preferences = AppPreferences.fromSharedPreferences(
      await SharedPreferences.getInstance(),
    );
    await preferences.setPlaybackMode('shuffle');
    final other = _track.copyWith(id: 'restore:other', title: '另一首');
    await preferences.setPlaybackSession(
      PlaybackSessionSnapshot(
        queueIds: [_track.id, other.id, _track.id],
        currentIndex: 2,
        position: const Duration(microseconds: 12000123),
        nextUpIds: [other.id],
        shuffle: PlaybackShuffleSnapshot(
          historyIds: [other.id, _track.id, other.id, _track.id],
          cursor: 3,
          remainingIds: [other.id],
        ),
      ),
    );
    final engine = _Engine();
    final gateway = _Gateway();
    final media = AudioServiceMediaSession();
    final coordinator = PlaybackCoordinator(
      engine: engine,
      cloudGateway: gateway,
      preferences: preferences,
      mediaSession: media,
    );
    addTearDown(() async {
      await coordinator.close();
      await engine.dispose();
    });
    var filesystemCalls = 0;
    await IOOverrides.runZoned(
      () async {
        await coordinator.restoreSession(availableTracks: [_track, other]);
        expect(coordinator.queue.map((track) => track.id), [
          _track.id,
          other.id,
          _track.id,
        ]);
        expect(coordinator.queueIndex, 2);
        expect(coordinator.status, PlaybackStatus.paused);
        expect(coordinator.position.inMicroseconds, 12000123);
        expect(preferences.playbackSession!.nextUpIds, [other.id]);
        expect(preferences.playbackSession!.shuffle!.historyIds, [
          other.id,
          _track.id,
          other.id,
          _track.id,
        ]);
        expect(media.mediaItem.value!.artUri, isNull);
        expect(media.queue.value.every((item) => item.artUri == null), isTrue);
        await coordinator.play();
        expect(coordinator.status, PlaybackStatus.error);
        expect(
          coordinator.playbackFailure!.kind,
          PlaybackFailureKind.permission,
        );
        expect(coordinator.playbackFailure!.message, contains('重新关联'));
      },
      createFile: (path) {
        filesystemCalls++;
        throw StateError('Restored media has no filesystem authorization');
      },
    );
    expect(filesystemCalls, 0);
    expect(gateway.calls, isEmpty);
    expect(engine.loads, 0);
    expect(engine.plays, 0);
  });

  testWidgets('restored artwork never opens an old file or network image', (
    tester,
  ) async {
    var filesystemCalls = 0;
    await IOOverrides.runZoned(
      () async {
        await tester.pumpWidget(MaterialApp(home: TrackArtwork(track: _track)));
        expect(find.byType(Image), findsNothing);
        expect(find.byIcon(Icons.music_note_outlined), findsOneWidget);
      },
      createFile: (path) {
        filesystemCalls++;
        throw StateError('Restored artwork has no filesystem authorization');
      },
    );
    expect(filesystemCalls, 0);
    expect(tester.takeException(), isNull);
  });
}
