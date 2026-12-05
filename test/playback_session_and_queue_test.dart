import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tuneberth/core/auth/auth_session.dart';
import 'package:tuneberth/core/auth/token_store.dart';
import 'package:tuneberth/core/network/open115_client.dart';
import 'package:tuneberth/core/network/open115_gateway.dart';
import 'package:tuneberth/core/storage/app_preferences.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/playback/domain/playback_engine.dart';
import 'package:tuneberth/features/playback/domain/playback_session_snapshot.dart';
import 'package:tuneberth/features/playback/domain/playback_source.dart';
import 'package:tuneberth/features/playback/presentation/playback_coordinator.dart';

final class SessionTestEngine implements PlaybackEngine {
  final controller = StreamController<PlaybackState>.broadcast();
  PlaybackState current = const PlaybackState(status: PlaybackStatus.idle);
  final loads = <Duration>[];
  int plays = 0;
  int pauses = 0;
  int seeks = 0;
  void emit(PlaybackState state) {
    current = state;
    controller.add(state);
  }

  @override
  Stream<PlaybackState> get states => controller.stream;
  @override
  Future<void> load(
    PlaybackSource source, {
    Duration position = Duration.zero,
  }) async {
    loads.add(position);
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
    plays++;
    emit(current.copyWith(status: PlaybackStatus.playing));
  }

  @override
  Future<void> pause() async {
    pauses++;
    emit(current.copyWith(status: PlaybackStatus.paused));
  }

  @override
  Future<void> seek(Duration position) async {
    seeks++;
    emit(current.copyWith(position: position));
  }

  @override
  Future<void> stop() async =>
      emit(const PlaybackState(status: PlaybackStatus.idle));
  @override
  Future<void> setVolume(double volume) async {}
  @override
  Future<void> setMuted(bool muted) async {}
  @override
  Future<List<AudioOutputDeviceInfo>> listAudioDevices() async => [];
  @override
  Future<void> setAudioDevice(String deviceId) async {}
  @override
  Future<void> dispose() => controller.close();
}

void main() {
  late Directory directory;
  late List<MusicTrack> tracks;
  late AppPreferences preferences;
  late Open115Client client;
  late AuthSession auth;
  late Open115Gateway gateway;
  final coordinators = <PlaybackCoordinator>[];
  final engines = <SessionTestEngine>[];

  Future<void> settle() => Future<void>.delayed(Duration.zero);
  PlaybackCoordinator create() {
    final engine = SessionTestEngine();
    engines.add(engine);
    final coordinator = PlaybackCoordinator(
      engine: engine,
      cloudGateway: gateway,
      preferences: preferences,
      random: Random(7),
    );
    coordinators.add(coordinator);
    return coordinator;
  }

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    preferences = AppPreferences.fromSharedPreferences(
      await SharedPreferences.getInstance(),
    );
    directory = await Directory.systemTemp.createTemp('tuneberth-session-');
    final file = await File('${directory.path}/silent.wav').writeAsBytes([0]);
    tracks = [
      for (var i = 0; i < 4; i++)
        MusicTrack(
          id: 'local:$i',
          sourceId: 'test',
          sourceType: MusicSourceType.local,
          title: 'Track $i',
          filePath: file.path,
          duration: const Duration(minutes: 3),
        ),
    ];
    client = Open115Client(
      httpClient: MockClient(
        (_) async => http.Response('unexpected network', 500),
      ),
    );
    auth = AuthSession(tokenStore: InMemoryTokenStore(), client: client);
    gateway = Open115Gateway(authSession: auth, client: client);
  });
  tearDown(() async {
    for (final coordinator in coordinators) {
      await coordinator.close();
    }
    for (final engine in engines) {
      await engine.dispose();
    }
    coordinators.clear();
    engines.clear();
    auth.dispose();
    client.dispose();
    await directory.delete(recursive: true);
  });

  test('snapshot validates untrusted or obsolete persisted data', () {
    for (final value in [
      null,
      '',
      '{broken',
      '{}',
      '{"version":2}',
      '{"version":1,"queue":[1],"index":0,"positionMs":0}',
      '{"version":1,"queue":["a"],"index":4,"positionMs":0}',
      '{"version":1,"queue":["a"],"index":0,"positionMs":-1}',
    ]) {
      expect(PlaybackSessionSnapshot.tryDecode(value), isNull);
    }
  });

  test('v3 snapshot preserves microseconds and logical order', () {
    final snapshot = PlaybackSessionSnapshot(
      queueIds: ['a', 'b', 'a', 'c'],
      currentIndex: 2,
      position: const Duration(microseconds: 12000007),
      nextUpIds: ['c', 'b'],
      shuffle: PlaybackShuffleSnapshot(
        historyIds: ['a', 'b', 'a'],
        cursor: 2,
        remainingIds: ['c'],
      ),
    );
    final encoded = jsonDecode(snapshot.encode()) as Map<String, dynamic>;
    expect(encoded['version'], 3);
    expect(encoded['positionMicroseconds'], 12000007);
    expect(encoded.containsKey('positionMs'), isFalse);
    final restored = PlaybackSessionSnapshot.tryDecode(snapshot.encode())!;
    expect(restored.currentIndex, 2);
    expect(restored.queueIds, ['a', 'b', 'a', 'c']);
    expect(restored.position, snapshot.position);
    expect(restored.nextUpIds, ['c', 'b']);
    expect(restored.shuffle?.historyIds, ['a', 'b', 'a']);
    expect(restored.shuffle?.cursor, 2);
    expect(restored.shuffle?.remainingIds, ['c']);
    final extended = jsonDecode(snapshot.encode()) as Map<String, dynamic>;
    extended['futureFeature'] = {'unknown': true};
    (extended['shuffle'] as Map)['futureOrderField'] = 123;
    expect(PlaybackSessionSnapshot.tryDecode(jsonEncode(extended))?.nextUpIds, [
      'c',
      'b',
    ]);
  });

  test('v1 and v2 sessions keep their legacy millisecond position', () {
    final legacy = PlaybackSessionSnapshot.tryDecode(
      '{"version":1,"queue":["a","b","a"],"index":2,"positionMs":12001}',
    )!;
    expect(legacy.currentIndex, 2);
    expect(legacy.position, const Duration(milliseconds: 12001));
    expect(legacy.nextUpIds, isEmpty);
    expect(legacy.shuffle, isNull);
    final v2 = PlaybackSessionSnapshot.tryDecode(
      jsonEncode({
        'version': 2,
        'queue': ['a', 'b', 'a', 'c'],
        'index': 2,
        'positionMs': 12001,
        'nextUp': ['c', 'b'],
        'shuffle': {
          'history': ['a', 'b', 'a'],
          'cursor': 2,
          'remaining': ['c'],
        },
      }),
    )!;
    expect(v2.position, const Duration(milliseconds: 12001));
    expect(v2.queueIds, ['a', 'b', 'a', 'c']);
    expect(v2.nextUpIds, ['c', 'b']);
    expect(v2.shuffle?.historyIds, ['a', 'b', 'a']);
    expect(v2.shuffle?.cursor, 2);
    expect(v2.shuffle?.remainingIds, ['c']);
    expect((jsonDecode(v2.encode()) as Map)['positionMicroseconds'], 12001000);
  });

  test('v3 position bounds and version types reject incompatible records', () {
    final valid = <String, Object?>{
      'version': 3,
      'queue': ['a'],
      'index': 0,
      'positionMicroseconds': 1,
      'nextUp': <String>[],
      'shuffle': null,
    };
    for (final position in [0, 1, 31536000000000]) {
      expect(
        PlaybackSessionSnapshot.tryDecode(
          jsonEncode({...valid, 'positionMicroseconds': position}),
        )?.position,
        Duration(microseconds: position),
      );
    }
    for (final invalid in [
      {...valid, 'version': 0},
      {...valid, 'version': 4},
      {...valid, 'version': 3.0},
      {...valid, 'version': '3'},
      {...valid, 'positionMicroseconds': -1},
      {...valid, 'positionMicroseconds': 31536000000001},
      {...valid, 'positionMicroseconds': 1.0},
      {...valid, 'positionMicroseconds': '1'},
      {...valid, 'positionMicroseconds': null, 'positionMs': 1},
      {...valid, 'version': 2, 'positionMs': 31536000001},
      {...valid, 'version': 1, 'positionMs': 31536000001},
    ]) {
      expect(PlaybackSessionSnapshot.tryDecode(jsonEncode(invalid)), isNull);
    }
  });

  test('v2 rejects inconsistent or oversized logical order', () {
    final valid = <String, Object?>{
      'version': 2,
      'queue': ['a', 'b', 'c'],
      'index': 1,
      'positionMs': 0,
      'nextUp': ['c'],
      'shuffle': {
        'history': ['a', 'b'],
        'cursor': 1,
        'remaining': ['c'],
      },
    };
    for (final invalid in [
      {
        ...valid,
        'nextUp': ['unknown'],
      },
      {
        ...valid,
        'nextUp': ['c', 'c'],
      },
      {...valid, 'nextUp': 'c'},
      {...valid, 'shuffle': []},
      {
        ...valid,
        'shuffle': {
          'history': ['a'],
          'cursor': 0,
          'remaining': ['c'],
        },
      },
      {
        ...valid,
        'shuffle': {
          'history': ['a', 'b'],
          'cursor': 2,
          'remaining': ['c'],
        },
      },
      {
        ...valid,
        'shuffle': {
          'history': ['a', 'b'],
          'cursor': 1,
          'remaining': ['b'],
        },
      },
      {
        ...valid,
        'shuffle': {
          'history': ['a', 'b'],
          'cursor': 1,
          'remaining': ['c', 'c'],
        },
      },
      {
        ...valid,
        'shuffle': {
          'history': ['a', 'b'],
          'cursor': 1,
          'remaining': ['unknown'],
        },
      },
      {
        ...valid,
        'shuffle': {
          'history': List.filled(10001, 'b'),
          'cursor': 0,
          'remaining': ['c'],
        },
      },
    ]) {
      expect(PlaybackSessionSnapshot.tryDecode(jsonEncode(invalid)), isNull);
    }
  });

  test(
    'queue and exact paused position survive restart without opening audio',
    () async {
      final first = create();
      await first.playQueue(tracks, startIndex: 2);
      engines.first.emit(
        engines.first.current.copyWith(position: const Duration(seconds: 42)),
      );
      await settle();
      await first.pause();
      await first.close();
      final restored = create();
      await restored.restoreSession(availableTracks: tracks);
      expect(
        restored.queue.map((track) => track.id),
        tracks.map((track) => track.id),
      );
      expect(restored.queueIndex, 2);
      expect(restored.position, const Duration(seconds: 42));
      expect(restored.status, PlaybackStatus.paused);
      expect(engines.last.loads, isEmpty);
      expect(engines.last.plays, 0);
      await restored.play();
      expect(engines.last.loads.single, const Duration(seconds: 42));
      expect(engines.last.plays, 1);
    },
  );

  test('restore prunes missing tracks and keeps selected identity rather than index', () async {
    await preferences.setPlaybackSession(
      PlaybackSessionSnapshot(
        queueIds: tracks.map((e) => e.id).toList(),
        currentIndex: 2,
        position: const Duration(seconds: 23),
      ),
    );
    final playback = create();
    await playback.restoreSession(availableTracks: tracks.skip(1).toList());
    expect(playback.currentTrack?.id, tracks[2].id);
    expect(playback.queueIndex, 1);
    expect(playback.position.inSeconds, 23);
  });

  test(
    'restart keeps the exact repeated queue occurrence after pruning',
    () async {
      final first = create();
      await first.playQueue([
        tracks[3],
        tracks[0],
        tracks[1],
        tracks[0],
        tracks[2],
      ], startIndex: 3);
      await first.seek(const Duration(seconds: 37));
      await first.close();
      expect(preferences.playbackSession?.currentIndex, 3);
      final restored = create();
      await restored.restoreSession(availableTracks: tracks.take(3).toList());
      expect(restored.queue.map((track) => track.id), [
        tracks[0].id,
        tracks[1].id,
        tracks[0].id,
        tracks[2].id,
      ]);
      expect(restored.queueIndex, 2);
      expect(restored.position.inSeconds, 37);
      expect(engines.last.loads, isEmpty);
      await restored.next();
      expect(restored.currentTrack?.id, tracks[2].id);
    },
  );

  test('temporary entries before a repeated occurrence do not shift its saved selection', () async {
    final first = create();
    await first.playQueue([
      tracks[3].copyWith(isTemporary: true),
      tracks[0],
      tracks[1],
      tracks[0],
    ], startIndex: 3);
    await first.seek(const Duration(seconds: 19));
    await first.close();
    expect(preferences.playbackSession?.queueIds, [
      tracks[0].id,
      tracks[1].id,
      tracks[0].id,
    ]);
    expect(preferences.playbackSession?.currentIndex, 2);
    final restored = create();
    await restored.restoreSession(availableTracks: tracks);
    expect(restored.queueIndex, 2);
    expect(restored.position.inSeconds, 19);
  });

  test('missing selection resets resume position and empty restore clears snapshot', () async {
    await preferences.setPlaybackSession(
      PlaybackSessionSnapshot(
        queueIds: [tracks[0].id, tracks[1].id],
        currentIndex: 0,
        position: const Duration(seconds: 23),
      ),
    );
    final playback = create();
    await playback.restoreSession(availableTracks: [tracks[1]]);
    expect(playback.position, Duration.zero);
    final empty = create();
    await empty.restoreSession(availableTracks: []);
    expect(empty.queue, isEmpty);
    expect(preferences.playbackSession, isNull);
  });

  test('restored selection can seek without loading or playing', () async {
    await preferences.setPlaybackSession(
      PlaybackSessionSnapshot(
        queueIds: [tracks[0].id],
        currentIndex: 0,
        position: Duration.zero,
      ),
    );
    final playback = create();
    await playback.restoreSession(availableTracks: tracks);
    await playback.seek(const Duration(seconds: 50));
    expect(engines.last.loads, isEmpty);
    expect(engines.last.seeks, 0);
    expect(preferences.playbackSession?.position.inSeconds, 50);
  });

  test(
    'queue reorder keeps active identity and audio source uninterrupted',
    () async {
      final playback = create();
      await playback.playQueue(tracks, startIndex: 1);
      playback.reorderQueue(1, 4);
      expect(playback.currentTrack?.id, tracks[1].id);
      expect(playback.queueIndex, 3);
      expect(engines.last.loads.length, 1);
      await playback.flushSession();
      expect(preferences.playbackSession?.currentIndex, 3);
    },
  );

  test(
    'removing paused current track loads successor but never resumes it',
    () async {
      final playback = create();
      await playback.playQueue(tracks);
      await playback.pause();
      await settle();
      final playCount = engines.last.plays;
      await playback.removeFromQueue(0);
      await settle();
      expect(playback.currentTrack?.id, tracks[1].id);
      expect(engines.last.plays, playCount);
      expect(playback.status, PlaybackStatus.paused);
    },
  );

  test(
    'shuffle visits each track once and previous follows actual history',
    () async {
      await preferences.setPlaybackMode('shuffle');
      final playback = create();
      await playback.playQueue(tracks);
      final visited = <String>[playback.currentTrack!.id];
      for (var i = 1; i < tracks.length; i++) {
        await playback.next();
        visited.add(playback.currentTrack!.id);
      }
      expect(visited.toSet().length, tracks.length);
      await playback.previous();
      expect(playback.currentTrack?.id, visited[2]);
      await playback.next();
      expect(playback.currentTrack?.id, visited[3]);
    },
  );

  test(
    'play next takes priority in shuffle and does not duplicate queue entries',
    () async {
      await preferences.setPlaybackMode('shuffle');
      final playback = create();
      await playback.playQueue(tracks);
      playback.playNext(tracks[3]);
      await playback.next();
      expect(playback.currentTrack?.id, tracks[3].id);
      expect(playback.queue.length, tracks.length);
    },
  );

  test(
    'shuffle restart keeps previous and forward history while paused',
    () async {
      await preferences.setPlaybackMode('shuffle');
      final first = create();
      await first.playQueue(tracks);
      await first.next();
      final middleId = first.currentTrack!.id;
      await first.next();
      final forwardId = first.currentTrack!.id;
      await first.previous();
      expect(first.currentTrack?.id, middleId);
      await first.close();
      final restored = create();
      await restored.restoreSession(availableTracks: tracks);
      expect(restored.status, PlaybackStatus.paused);
      expect(engines.last.loads, isEmpty);
      expect(engines.last.plays, 0);
      await restored.previous();
      expect(restored.currentTrack?.id, tracks[0].id);
      await restored.next();
      expect(restored.currentTrack?.id, middleId);
      await restored.next();
      expect(restored.currentTrack?.id, forwardId);
    },
  );

  test(
    'shuffle restart completes the remaining bag before another cycle',
    () async {
      await preferences.setPlaybackMode('shuffle');
      final first = create();
      await first.playQueue(tracks);
      final visited = [first.currentTrack!.id];
      await first.next();
      visited.add(first.currentTrack!.id);
      await first.close();
      final remaining = preferences.playbackSession!.shuffle!.remainingIds;
      expect(remaining.length, 2);
      final restored = create();
      await restored.restoreSession(availableTracks: tracks);
      expect(preferences.playbackSession!.shuffle!.remainingIds, remaining);
      await restored.next();
      visited.add(restored.currentTrack!.id);
      await restored.next();
      visited.add(restored.currentTrack!.id);
      expect(visited.toSet().length, tracks.length);
    },
  );

  test(
    'restart preserves multiple next-up requests in shuffle order',
    () async {
      await preferences.setPlaybackMode('shuffle');
      final first = create();
      await first.playQueue(tracks);
      first.playNext(tracks[2]);
      first.playNext(tracks[3]);
      await first.close();
      expect(preferences.playbackSession!.nextUpIds, [
        tracks[3].id,
        tracks[2].id,
      ]);
      final restored = create();
      await restored.restoreSession(availableTracks: tracks);
      await restored.next();
      expect(restored.currentTrack?.id, tracks[3].id);
      await restored.next();
      expect(restored.currentTrack?.id, tracks[2].id);
      await restored.flushSession();
      expect(preferences.playbackSession!.nextUpIds, isEmpty);
    },
  );

  test(
    'persisted shuffle history stays bounded across repeated cycles',
    () async {
      await preferences.setPlaybackMode('shuffle');
      final history = [
        for (var index = 0; index < PlaybackShuffleSnapshot.maxHistory; index++)
          tracks[(index + 1) % 2].id,
      ];
      await preferences.setPlaybackSession(
        PlaybackSessionSnapshot(
          queueIds: tracks.map((track) => track.id).toList(),
          currentIndex: 0,
          position: Duration.zero,
          shuffle: PlaybackShuffleSnapshot(
            historyIds: history,
            cursor: history.length - 1,
            remainingIds: [tracks[2].id, tracks[3].id],
          ),
        ),
      );
      final playback = create();
      await playback.restoreSession(availableTracks: tracks);
      await playback.next();
      await playback.flushSession();
      final persisted = preferences.playbackSession!;
      expect(
        persisted.shuffle!.historyIds.length,
        PlaybackShuffleSnapshot.maxHistory,
      );
      expect(persisted.shuffle!.cursor, PlaybackShuffleSnapshot.maxHistory - 1);
      expect(persisted.shuffle!.historyIds.first, history[1]);
      expect(persisted.shuffle!.historyIds.last, playback.currentTrack!.id);
    },
  );

  test('missing history and next-up tracks are pruned without moving the cursor to a future entry', () async {
    await preferences.setPlaybackMode('shuffle');
    await preferences.setPlaybackSession(
      PlaybackSessionSnapshot(
        queueIds: tracks.map((track) => track.id).toList(),
        currentIndex: 2,
        position: Duration.zero,
        nextUpIds: [tracks[1].id, tracks[3].id],
        shuffle: PlaybackShuffleSnapshot(
          historyIds: [tracks[0].id, tracks[1].id, tracks[2].id, tracks[3].id],
          cursor: 2,
          remainingIds: [],
        ),
      ),
    );
    final restored = create();
    await restored.restoreSession(
      availableTracks: [tracks[0], tracks[2], tracks[3]],
    );
    expect(restored.queueIndex, 1);
    expect(preferences.playbackSession!.shuffle!.cursor, 1);
    expect(preferences.playbackSession!.shuffle!.historyIds, [
      tracks[0].id,
      tracks[2].id,
      tracks[3].id,
    ]);
    expect(preferences.playbackSession!.nextUpIds, [tracks[3].id]);
    await restored.previous();
    expect(restored.currentTrack?.id, tracks[0].id);
    await restored.next();
    expect(restored.currentTrack?.id, tracks[3].id);
  });

  test('missing selected shuffle track resets history but retains valid next-up intent', () async {
    await preferences.setPlaybackMode('shuffle');
    await preferences.setPlaybackSession(
      PlaybackSessionSnapshot(
        queueIds: tracks.map((track) => track.id).toList(),
        currentIndex: 1,
        position: const Duration(seconds: 28),
        nextUpIds: [tracks[3].id],
        shuffle: PlaybackShuffleSnapshot(
          historyIds: [tracks[0].id, tracks[1].id, tracks[2].id],
          cursor: 1,
          remainingIds: [tracks[3].id],
        ),
      ),
    );
    final restored = create();
    await restored.restoreSession(
      availableTracks: [tracks[0], tracks[2], tracks[3]],
    );
    expect(restored.currentTrack?.id, tracks[0].id);
    expect(restored.position, Duration.zero);
    expect(preferences.playbackSession!.shuffle!.historyIds, [tracks[0].id]);
    await restored.next();
    expect(restored.currentTrack?.id, tracks[3].id);
  });

  test(
    'v1 repeated selection upgrades to v3 without changing its occurrence',
    () async {
      SharedPreferences.setMockInitialValues({
        'tuneberth.playback.session': jsonEncode({
          'version': 1,
          'queue': [tracks[0].id, tracks[1].id, tracks[0].id],
          'index': 2,
          'positionMs': 22000,
        }),
      });
      preferences = AppPreferences.fromSharedPreferences(
        await SharedPreferences.getInstance(),
      );
      final restored = create();
      await restored.restoreSession(availableTracks: tracks);
      expect(restored.queueIndex, 2);
      expect(restored.position.inSeconds, 22);
      final json = jsonDecode(preferences.playbackSession!.encode()) as Map;
      expect(json['version'], 3);
      expect(json['positionMicroseconds'], 22000000);
    },
  );

  test(
    'changing playback mode persists the reset shuffle history immediately',
    () async {
      await preferences.setPlaybackMode('repeatOne');
      final playback = create();
      await playback.playQueue(tracks, startIndex: 1);
      await playback.cyclePlaybackMode();
      expect(playback.mode, PlaybackMode.shuffle);
      expect(preferences.playbackSession!.shuffle!.historyIds, [tracks[1].id]);
      expect(preferences.playbackSession!.shuffle!.remainingIds.toSet(), {
        tracks[0].id,
        tracks[2].id,
        tracks[3].id,
      });
    },
  );

  test(
    'adding to empty queue selects paused track and clear is durable',
    () async {
      final playback = create();
      playback.addToQueue(tracks.first);
      await playback.flushSession();
      expect(playback.hasTrack, isTrue);
      expect(engines.last.plays, 0);
      expect(preferences.playbackSession?.queueIds, [tracks.first.id]);
      await playback.clearQueue();
      expect(preferences.playbackSession, isNull);
    },
  );

  test('sleep deadline pauses and can be cancelled', () async {
    final playback = create();
    await playback.playQueue(tracks);
    playback.setSleepTimer(after: const Duration(milliseconds: 20));
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(engines.last.pauses, 1);
    expect(playback.sleepDeadline, isNull);
    playback.setSleepTimer(after: const Duration(milliseconds: 20));
    playback.setSleepTimer();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(engines.last.pauses, 1);
  });

  test('sleep after current track prevents automatic queue advance', () async {
    final playback = create();
    await playback.playQueue(tracks);
    playback.setSleepTimer(afterCurrentTrack: true);
    engines.last.emit(
      engines.last.current.copyWith(status: PlaybackStatus.completed),
    );
    await settle();
    expect(playback.queueIndex, 0);
    expect(engines.last.loads.length, 1);
    expect(playback.sleepAfterCurrentTrack, isFalse);
  });
}
