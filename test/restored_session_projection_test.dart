import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
// Observe writes accidentally issued during prepared hydration or rejection.
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:tuneberth/core/backup/backup_restore_identity.dart';
import 'package:tuneberth/core/lifecycle/runtime_graph_lifecycle.dart';
import 'package:tuneberth/core/network/cloud115_gateway.dart';
import 'package:tuneberth/core/storage/app_preferences.dart';
import 'package:tuneberth/features/library/data/tuneberth_library_repository.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/playback/data/media_kit_playback_engine.dart';
import 'package:tuneberth/features/playback/domain/playback_engine.dart';
import 'package:tuneberth/features/playback/domain/playback_session_snapshot.dart';
import 'package:tuneberth/features/playback/domain/playback_source.dart';
import 'package:tuneberth/features/playback/domain/system_media_session.dart';
import 'package:tuneberth/features/playback/presentation/playback_coordinator.dart';

const _libraryId = '0123456789abcdef0123456789abcdef';
const _unknown = RestoredTrackReference(
  libraryId: _libraryId,
  trackId: 'missing:unknown',
);
const _knownOrigin = RestoredTrackOrigin(
  libraryId: _libraryId,
  trackId: 'missing:local',
  sourceType: MusicSourceType.local,
  wasLocalIdentityPinned: true,
);
const _known = RestoredTrackReference(
  libraryId: _libraryId,
  trackId: 'missing:local',
  knownOrigin: _knownOrigin,
);
const _ordinary = MusicTrack(
  id: 'cloud:ordinary',
  sourceId: 'ordinary',
  sourceType: MusicSourceType.cloud115,
  title: 'Library row',
);

Map<String, RestoredTrackReference> _references() => {
  _unknown.mappedId: _unknown,
  _known.mappedId: _known,
};

PlaybackSessionSnapshot _session() => PlaybackSessionSnapshot(
  queueIds: [_unknown.mappedId, _known.mappedId, _unknown.mappedId],
  currentIndex: 2,
  position: const Duration(microseconds: 12000123),
  nextUpIds: [_known.mappedId],
  shuffle: PlaybackShuffleSnapshot(
    historyIds: [
      _known.mappedId,
      _unknown.mappedId,
      _known.mappedId,
      _unknown.mappedId,
      _known.mappedId,
    ],
    cursor: 3,
    remainingIds: [_known.mappedId],
  ),
);

MusicTrack _restoredRow({RestoredTrackOrigin origin = _knownOrigin}) =>
    MusicTrack(
      id: _known.mappedId,
      sourceId: 'untrusted-old-source',
      sourceType: MusicSourceType.unresolved,
      title: 'Known library metadata',
      filePath: '/never-authorized/audio.flac',
      artwork: Uri.https('never-authorized.invalid', '/cover.jpg'),
      restoredFrom: origin,
    );

final class _Store extends InMemorySharedPreferencesStore {
  _Store() : super.empty();

  final writes = <String>[];

  @override
  Future<bool> setValue(String valueType, String key, Object value) {
    writes.add(key);
    return super.setValue(valueType, key, value);
  }

  @override
  Future<bool> remove(String key) {
    writes.add('remove:$key');
    return super.remove(key);
  }
}

final class _Repository extends Fake implements TuneberthLibraryRepository {
  final calls = <Symbol>[];

  @override
  dynamic noSuchMethod(Invocation invocation) {
    calls.add(invocation.memberName);
    throw StateError('Session projection must not access repository services');
  }
}

final class _Gateway extends Fake implements Cloud115Gateway {
  final calls = <Symbol>[];

  @override
  int get sessionEpoch => 0;

  @override
  dynamic noSuchMethod(Invocation invocation) {
    calls.add(invocation.memberName);
    throw StateError('Session projection must not access cloud sources');
  }
}

final class _Engine extends NoopPlaybackEngine {
  final commands = <String>[];
  Completer<void>? configurationGate;

  @override
  Future<void> setVolume(double volume) async {
    await configurationGate?.future;
  }

  @override
  Future<void> load(
    PlaybackSource source, {
    Duration position = Duration.zero,
  }) async => commands.add('load');

  @override
  Future<void> play() async => commands.add('play');
  @override
  Future<void> pause() async => commands.add('pause');
  @override
  Future<void> stop() async => commands.add('stop');
  @override
  Future<void> seek(Duration position) async => commands.add('seek');
}

final class _Media implements SystemMediaSession {
  int publications = 0;

  @override
  void bindControls(SystemMediaControls controls) {}
  @override
  Future<void> updateMetadata(MusicTrack? track) async => publications++;
  @override
  Future<void> updateQueueMetadata(List<MusicTrack> tracks, int index) async =>
      publications++;
  @override
  Future<void> updatePlaybackState(
    PlaybackState state, {
    bool canGoNext = false,
    bool canGoPrevious = false,
  }) async => publications++;
  @override
  Future<void> dispose() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _Store store;
  late AppPreferences preferences;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    store = _Store();
    SharedPreferencesStorePlatform.instance = store;
    preferences = AppPreferences.fromSharedPreferences(
      await SharedPreferences.getInstance(),
    );
    await preferences.setPlaybackMode('shuffle');
    await preferences.setPlaybackSession(_session());
    store.writes.clear();
  });

  test('ordinary startup projects known and unknown missing rows without media I/O', () async {
    final engine = _Engine();
    final gateway = _Gateway();
    final repository = _Repository();
    final playback = PlaybackCoordinator(
      engine: engine,
      cloudGateway: gateway,
      repository: repository,
      preferences: preferences,
    );
    addTearDown(() async {
      await playback.close();
      await engine.dispose();
    });
    var fileReads = 0;
    await IOOverrides.runZoned(
      () async {
        await playback.restoreSession(
          availableTracks: const [],
          trackReferences: _references(),
        );
        expect(playback.queue.map((track) => track.id), _session().queueIds);
        expect(playback.queueIndex, 2);
        expect(playback.position.inMicroseconds, 12000123);
        expect(playback.status, PlaybackStatus.paused);
        final unknown = playback.queue.first;
        final known = playback.queue[1];
        for (final track in [unknown, known]) {
          expect(track.title, '来源缺失');
          expect(track.sourceId, isEmpty);
          expect(track.sourceType, MusicSourceType.unresolved);
          expect(track.isTemporary, isFalse);
          expect(track.needsRelink, isTrue);
          expect(track.isLocal || track.isCloud || track.isOffline, isFalse);
          expect(track.filePath, isEmpty);
          expect(track.pickCode, isEmpty);
          expect(track.artwork, isNull);
        }
        expect(unknown.restoredFrom, isNull);
        expect(known.restoredFrom, _knownOrigin);
        expect(preferences.playbackSession!.encode(), _session().encode());
        expect(engine.commands, isEmpty);
        await playback.play();
        expect(playback.status, PlaybackStatus.error);
        expect(playback.currentTrack!.id, _unknown.mappedId);
        expect(engine.commands, isEmpty);
        await playback.playQueueIndex(1);
        expect(playback.status, PlaybackStatus.error);
        expect(engine.commands, isEmpty);
      },
      createFile: (path) {
        fileReads++;
        throw StateError('Restored media has no filesystem grant');
      },
    );
    expect(fileReads, 0);
    expect(gateway.calls, isEmpty);
    expect(repository.calls, isEmpty);
  });

  test(
    'prepared projection remains pure through activation catalog refresh',
    () async {
      final lifecycle = RuntimeGraphLifecycle.preparing();
      final engine = _Engine();
      final media = _Media();
      final gateway = _Gateway();
      final repository = _Repository();
      final playback = PlaybackCoordinator(
        engine: engine,
        cloudGateway: gateway,
        repository: repository,
        preferences: preferences,
        mediaSession: media,
        lifecycle: lifecycle,
      );
      addTearDown(() async {
        lifecycle.retire();
        await playback.close();
        await engine.dispose();
      });
      var fileReads = 0;
      await IOOverrides.runZoned(
        () async {
          await playback.hydratePreparedSession(
            snapshot: _session(),
            tracks: const [],
            trackReferences: _references(),
          );
          lifecycle.markPrepared();
          lifecycle.beginActivation();
          playback.refreshPreparedCatalogForActivation(const []);
          final beforeConflict = playback.queue.toList();
          expect(
            () => playback.refreshPreparedCatalogForActivation([
              _ordinary.copyWith(id: _known.mappedId),
            ]),
            throwsFormatException,
          );
          expect(playback.queue, beforeConflict);
          expect(playback.queue.map((track) => track.id), _session().queueIds);
          expect(playback.queueIndex, 2);
          expect(playback.position.inMicroseconds, 12000123);
          expect(playback.queue.first.restoredFrom, isNull);
          expect(playback.queue[1].restoredFrom, _knownOrigin);
          expect(playback.status, PlaybackStatus.paused);
        },
        createFile: (path) {
          fileReads++;
          throw StateError('Prepared projection cannot open media');
        },
      );
      expect(fileReads, 0);
      expect(store.writes, isEmpty);
      expect(media.publications, 0);
      expect(engine.commands, isEmpty);
      expect(repository.calls, isEmpty);
      expect(gateway.calls, isEmpty);
      expect(preferences.playbackSession!.encode(), _session().encode());
      lifecycle.activate();
      await playback.flushSession(requireConfirmation: true);
      expect(preferences.playbackSession!.encode(), _session().encode());
    },
  );

  final invalidCatalogs =
      <
        ({
          String name,
          List<MusicTrack> tracks,
          Map<String, RestoredTrackReference> references,
        })
      >[
        (
          name: 'noncanonical reference key',
          tracks: const [],
          references: {'wrong-key': _unknown},
        ),
        (
          name: 'invalid unused reference',
          tracks: const [],
          references: {
            ..._references(),
            'unused': const RestoredTrackReference(
              libraryId: 'invalid',
              trackId: 'missing:unused',
            ),
          },
        ),
        (
          name: 'reference origin identity mismatch',
          tracks: const [],
          references: {
            _known.mappedId: const RestoredTrackReference(
              libraryId: _libraryId,
              trackId: 'missing:local',
              knownOrigin: RestoredTrackOrigin(
                libraryId: _libraryId,
                trackId: 'different',
                sourceType: MusicSourceType.local,
              ),
            ),
          },
        ),
        (
          name: 'playable row collision',
          tracks: [_ordinary.copyWith(id: _known.mappedId)],
          references: _references(),
        ),
        (
          name: 'unresolved row without origin',
          tracks: [
            _ordinary.copyWith(
              id: _known.mappedId,
              sourceType: MusicSourceType.unresolved,
            ),
          ],
          references: _references(),
        ),
        (
          name: 'unresolved row with a different original identity',
          tracks: [
            _restoredRow(
              origin: const RestoredTrackOrigin(
                libraryId: _libraryId,
                trackId: 'other-local',
                sourceType: MusicSourceType.local,
              ),
            ),
          ],
          references: _references(),
        ),
        (
          name: 'unresolved row with a different known source type',
          tracks: [
            _restoredRow(
              origin: const RestoredTrackOrigin(
                libraryId: _libraryId,
                trackId: 'missing:local',
                sourceType: MusicSourceType.cloud115,
              ),
            ),
          ],
          references: _references(),
        ),
        (
          name: 'unresolved row with an invalid pinned authorization flag',
          tracks: [_restoredRow().copyWith(localIdentityPinned: true)],
          references: _references(),
        ),
      ];
  for (final prepared in [false, true]) {
    for (final invalid in invalidCatalogs) {
      test(
        '${prepared ? 'prepared' : 'ordinary'} rejects ${invalid.name} before mutating the session',
        () async {
          final lifecycle = prepared
              ? RuntimeGraphLifecycle.preparing()
              : RuntimeGraphLifecycle.active();
          final engine = _Engine();
          final media = _Media();
          final gateway = _Gateway();
          final playback = PlaybackCoordinator(
            engine: engine,
            cloudGateway: gateway,
            preferences: preferences,
            mediaSession: media,
            lifecycle: lifecycle,
          );
          addTearDown(() async {
            if (prepared) lifecycle.retire();
            await playback.close();
            await engine.dispose();
          });
          final before = preferences.playbackSession!.encode();
          await expectLater(
            prepared
                ? playback.hydratePreparedSession(
                    snapshot: _session(),
                    tracks: invalid.tracks,
                    trackReferences: invalid.references,
                  )
                : playback.restoreSession(
                    availableTracks: invalid.tracks,
                    trackReferences: invalid.references,
                  ),
            throwsFormatException,
          );
          expect(playback.queue, isEmpty);
          expect(playback.queueIndex, -1);
          expect(playback.currentTrack, isNull);
          expect(playback.status, PlaybackStatus.idle);
          expect(playback.position, Duration.zero);
          expect(preferences.playbackSession!.encode(), before);
          expect(store.writes, isEmpty);
          expect(media.publications, 0);
          expect(engine.commands, isEmpty);
          expect(gateway.calls, isEmpty);
        },
      );
    }
  }

  test('matching unresolved rows retain metadata while pinned origin knowledge may differ', () async {
    const unpinnedOrigin = RestoredTrackOrigin(
      libraryId: _libraryId,
      trackId: 'missing:local',
      sourceType: MusicSourceType.local,
    );
    for (final origins in [
      (reference: _knownOrigin, row: unpinnedOrigin),
      (reference: unpinnedOrigin, row: _knownOrigin),
      (reference: null, row: _knownOrigin),
    ]) {
      final engine = _Engine();
      final playback = PlaybackCoordinator(
        engine: engine,
        cloudGateway: _Gateway(),
        preferences: preferences,
      );
      final row = _restoredRow(origin: origins.row);
      await playback.restoreSession(
        availableTracks: [row],
        trackReferences: {
          ..._references(),
          _known.mappedId: RestoredTrackReference(
            libraryId: _known.libraryId,
            trackId: _known.trackId,
            knownOrigin: origins.reference,
          ),
        },
      );
      expect(playback.queue[1], same(row));
      expect(playback.queue[1].title, 'Known library metadata');
      expect(playback.queue[1].restoredFrom, origins.row);
      expect(engine.commands, isEmpty);
      await playback.close();
      await engine.dispose();
    }
  });

  test(
    'both restoration entries copy mutable catalog and reference inputs',
    () async {
      for (final prepared in [false, true]) {
        final lifecycle = prepared
            ? RuntimeGraphLifecycle.preparing()
            : RuntimeGraphLifecycle.active();
        final engine = _Engine()..configurationGate = Completer<void>();
        final playback = PlaybackCoordinator(
          engine: engine,
          cloudGateway: _Gateway(),
          preferences: preferences,
          lifecycle: lifecycle,
        );
        final tracks = [_restoredRow()];
        final references = _references();
        final restoration = prepared
            ? playback.hydratePreparedSession(
                snapshot: _session(),
                tracks: tracks,
                trackReferences: references,
              )
            : playback.restoreSession(
                availableTracks: tracks,
                trackReferences: references,
              );
        tracks.clear();
        references.clear();
        engine.configurationGate!.complete();
        await restoration;
        expect(playback.queue.map((track) => track.id), _session().queueIds);
        expect(playback.queue[1].title, 'Known library metadata');
        if (prepared) lifecycle.retire();
        await playback.close();
        await engine.dispose();
      }
    },
  );

  test(
    'startup without a catalog preserves the durable session without writes',
    () async {
      final engine = _Engine();
      final gateway = _Gateway();
      final media = _Media();
      final playback = PlaybackCoordinator(
        engine: engine,
        cloudGateway: gateway,
        preferences: preferences,
        mediaSession: media,
      );
      addTearDown(() async {
        await playback.close();
        await engine.dispose();
      });
      final before = preferences.playbackSession!.encode();
      await playback.restoreSession();
      await playback.restoreSession(trackReferences: _references());
      expect(playback.queue, isEmpty);
      expect(playback.queueIndex, -1);
      expect(playback.status, PlaybackStatus.idle);
      expect(preferences.playbackSession!.encode(), before);
      expect(store.writes, isEmpty);
      expect(media.publications, 0);
      expect(engine.commands, isEmpty);
      expect(gateway.calls, isEmpty);
    },
  );

  test(
    'legacy dangling identities still prune only during ordinary startup',
    () async {
      final saved = PlaybackSessionSnapshot(
        queueIds: [_ordinary.id, 'legacy:missing', _ordinary.id],
        currentIndex: 2,
        position: const Duration(microseconds: 12000123),
      );
      await preferences.setPlaybackSession(saved);
      final engine = _Engine();
      final playback = PlaybackCoordinator(
        engine: engine,
        cloudGateway: _Gateway(),
        preferences: preferences,
      );
      await playback.restoreSession(availableTracks: [_ordinary]);
      expect(playback.queue.map((track) => track.id), [
        _ordinary.id,
        _ordinary.id,
      ]);
      expect(playback.queueIndex, 1);
      expect(playback.position.inMicroseconds, 12000123);
      await playback.close();
      await engine.dispose();

      final preparedLifecycle = RuntimeGraphLifecycle.preparing();
      final preparedEngine = _Engine();
      final prepared = PlaybackCoordinator(
        engine: preparedEngine,
        cloudGateway: _Gateway(),
        preferences: preferences,
        lifecycle: preparedLifecycle,
      );
      await expectLater(
        prepared.hydratePreparedSession(snapshot: saved, tracks: [_ordinary]),
        throwsStateError,
      );
      expect(prepared.queue, isEmpty);
      preparedLifecycle.retire();
      await prepared.close();
      await preparedEngine.dispose();
    },
  );

  test('flush and repeated close/reopen preserve occurrences and complete shuffle traversal', () async {
    for (var cycle = 0; cycle < 3; cycle++) {
      final engine = _Engine();
      final gateway = _Gateway();
      final playback = PlaybackCoordinator(
        engine: engine,
        cloudGateway: gateway,
        preferences: preferences,
      );
      await playback.restoreSession(
        availableTracks: const [],
        trackReferences: _references(),
      );
      playback.updateLibraryTracks(const []);
      expect(playback.queue.map((track) => track.id), _session().queueIds);
      expect(playback.queueIndex, 2);
      expect(playback.queue.every((track) => track.needsRelink), isTrue);
      expect(playback.queue.first.restoredFrom, isNull);
      expect(playback.queue[1].restoredFrom, _knownOrigin);
      await playback.flushSession(requireConfirmation: true);
      expect(preferences.playbackSession!.encode(), _session().encode());
      await playback.close();
      expect(preferences.playbackSession!.encode(), _session().encode());
      expect(engine.commands, isEmpty);
      expect(gateway.calls, isEmpty);
      await engine.dispose();
    }
  });

  test('catalog refresh cannot replace a projection with an unauthorized playable row', () async {
    final engine = _Engine();
    final gateway = _Gateway();
    final media = _Media();
    final playback = PlaybackCoordinator(
      engine: engine,
      cloudGateway: gateway,
      preferences: preferences,
      mediaSession: media,
    );
    addTearDown(() async {
      await playback.close();
      await engine.dispose();
    });
    await playback.restoreSession(
      availableTracks: const [],
      trackReferences: _references(),
    );
    final before = playback.queue.toList();
    final savedSession = preferences.playbackSession!.encode();
    final publications = media.publications;
    store.writes.clear();
    playback.updateLibraryTracks([_ordinary.copyWith(id: _unknown.mappedId)]);
    // The void public control reports command errors asynchronously. Let its
    // accepted command and error handler settle before checking side effects.
    await Future<void>.delayed(Duration.zero);
    expect(playback.queue, before);
    expect(playback.queueIndex, 2);
    expect(playback.position.inMicroseconds, 12000123);
    expect(preferences.playbackSession!.encode(), savedSession);
    expect(store.writes, isEmpty);
    expect(media.publications, publications);
    expect(engine.commands, isEmpty);
    expect(gateway.calls, isEmpty);
    await playback.flushSession(requireConfirmation: true);
    expect(playback.queue, before);
    expect(playback.queueIndex, 2);
    expect(playback.position.inMicroseconds, 12000123);
    expect(preferences.playbackSession!.encode(), _session().encode());
    expect(media.publications, publications);
    expect(engine.commands, isEmpty);
    expect(gateway.calls, isEmpty);
  });
}
