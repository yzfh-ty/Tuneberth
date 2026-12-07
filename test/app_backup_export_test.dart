import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
// Gate actual durable reads rather than only an application busy flag.
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart' show DatabaseException;
import 'package:tuneberth/app/app_dependencies.dart';
import 'package:tuneberth/core/auth/auth_tokens.dart';
import 'package:tuneberth/core/auth/token_store.dart';
import 'package:tuneberth/core/backup/backup_archive.dart';
import 'package:tuneberth/core/network/open115_client.dart';
import 'package:tuneberth/core/storage/app_preferences.dart';
import 'package:tuneberth/core/storage/music_database.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/playback/data/media_kit_playback_engine.dart';
import 'package:tuneberth/features/playback/domain/playback_engine.dart';
import 'package:tuneberth/features/playback/domain/playback_session_snapshot.dart';
import 'package:tuneberth/features/playback/domain/playback_source.dart';

const _first = MusicTrack(
  id: 'local:backup-first',
  sourceId: '/fixture/backup-first.flac',
  sourceType: MusicSourceType.local,
  title: 'First saved song',
  filePath: '/fixture/backup-first.flac',
  extension: 'flac',
  duration: Duration(minutes: 3),
);
const _second = MusicTrack(
  id: 'local:backup-second',
  sourceId: '/fixture/backup-second.flac',
  sourceType: MusicSourceType.local,
  title: 'Second saved song',
  filePath: '/fixture/backup-second.flac',
  extension: 'flac',
  duration: Duration(minutes: 4),
);
const _credentials = AuthTokens(
  accessToken: 'private-fixture-access-token',
  refreshToken: 'private-fixture-refresh-token',
);
const _device = 'private-fixture-output-device';
const _operation = 'private-fixture-download-migration';
const _grant = 'private-fixture-document-provider-grant';

final class _Gate {
  final entered = Completer<void>();
  final _released = Completer<void>();

  Future<void> hold() {
    if (!entered.isCompleted) entered.complete();
    return _released.future;
  }

  void open() {
    if (!_released.isCompleted) _released.complete();
  }
}

final class _Store extends InMemorySharedPreferencesStore {
  _Store() : super.empty();

  _Gate? readGate;
  int readsBeforeHold = 0;
  bool rejectSessionWrites = false;
  final writes = <String>[];

  @override
  Future<bool> setValue(String valueType, String key, Object value) async {
    writes.add(key);
    if (rejectSessionWrites && key.endsWith('tuneberth.playback.session')) {
      return false;
    }
    return super.setValue(valueType, key, value);
  }

  @override
  Future<Map<String, Object>> getAll() async {
    final gate = readGate;
    if (gate != null) {
      if (readsBeforeHold > 0) {
        readsBeforeHold--;
      } else {
        readGate = null;
        await gate.hold();
      }
    }
    return super.getAll();
  }
}

final class _Engine extends NoopPlaybackEngine {
  int loads = 0;
  int plays = 0;
  int disposals = 0;

  @override
  Future<void> load(
    PlaybackSource source, {
    Duration position = Duration.zero,
  }) async {
    loads++;
    await super.load(source, position: position);
  }

  @override
  Future<void> play() async {
    plays++;
    await super.play();
  }

  @override
  Future<void> dispose() async {
    disposals++;
    await super.dispose();
  }
}

Future<void> _turns() async {
  for (var index = 0; index < 8; index++) {
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late SharedPreferencesStorePlatform originalStore;
  late _Store store;
  late AppPreferences preferences;
  late MusicDatabase database;
  late InMemoryTokenStore tokens;
  late _Engine engine;
  late AppDependencies graph;
  _Gate? heldRead;
  late int playlistId;
  late int emptyPlaylistId;
  var requests = 0;

  setUp(() async {
    originalStore = SharedPreferencesStorePlatform.instance;
    SharedPreferences.setMockInitialValues({});
    store = _Store();
    SharedPreferencesStorePlatform.instance = store;
    final rawPreferences = await SharedPreferences.getInstance();
    // Even unrelated platform values must not leak through a portable export.
    await rawPreferences.setString(
      'fixture.account.credentials',
      _credentials.accessToken,
    );
    await rawPreferences.setString('fixture.android.document_grant', _grant);
    preferences = AppPreferences.fromSharedPreferences(rawPreferences);
    await preferences.setThemeMode(ThemeMode.light);
    await preferences.setVolume(0.42);
    await preferences.setMuted(true);
    await preferences.setLyricOffset(
      _first.id,
      const Duration(milliseconds: 1250),
    );
    await preferences.setAudioOutputDevice(_device);
    await preferences.setOfflineDirectoryJson(_operation);
    await preferences.setPlaybackSession(
      PlaybackSessionSnapshot(
        queueIds: [_first.id, _second.id, _first.id],
        currentIndex: 2,
        position: const Duration(milliseconds: 18250),
        nextUpIds: [_second.id],
      ),
    );
    database = await MusicDatabase.openInMemory();
    await database.upsertTracks([_first, _second]);
    await database.setFavorite(_second.id, true);
    playlistId = await database.createPlaylist('Saved collection');
    await database.addTracksToPlaylist(playlistId, [_second.id, _first.id]);
    emptyPlaylistId = await database.createPlaylist('Empty collection');
    await database.recordPlayback(
      _first.id,
      positionMs: 32000,
      incrementPlayCount: true,
    );
    await database.recordPlayback(
      _second.id,
      positionMs: 99500,
      incrementPlayCount: true,
    );
    await database.recordPlayback(
      _second.id,
      positionMs: 99500,
      incrementPlayCount: true,
    );
    requests = 0;
    tokens = InMemoryTokenStore(_credentials);
    engine = _Engine();
    graph = AppDependencies.createInMemory(
      tokenStore: tokens,
      open115Client: Open115Client(
        httpClient: MockClient((_) async {
          requests++;
          throw StateError('Backup must not request media or account data');
        }),
      ),
      preferences: preferences,
      database: database,
      playbackEngine: engine,
    );
    await graph.playbackCoordinator.restoreSession(
      availableTracks: [_first, _second],
    );
    heldRead = null;
  });

  tearDown(() async {
    heldRead?.open();
    store.rejectSessionWrites = false;
    await graph.dispose();
    SharedPreferencesStorePlatform.instance = originalStore;
  });

  test('portable export decodes saved collections, history, settings and current queue without credentials or media access', () async {
    expect(graph.canExportBackup, isTrue);
    final playback = graph.playbackCoordinator;
    expect(playback.status, PlaybackStatus.paused);
    final bytes = await graph.captureBackupArchive();
    final archive = const BackupArchiveCodec().decode(bytes);
    expect(archive.sourceLibraryId, await database.getBackupLibraryId());
    expect(archive.createdAtMillis, greaterThan(0));
    expect(archive.database.tracks.map((row) => row.track.id).toSet(), {
      _first.id,
      _second.id,
    });
    expect(archive.database.favorites.single.trackId, _second.id);
    expect(
      {for (final row in archive.database.playlists) row.id: row.name},
      {playlistId: 'Saved collection', emptyPlaylistId: 'Empty collection'},
    );
    final items =
        archive.database.playlistItems
            .where((row) => row.playlistId == playlistId)
            .toList()
          ..sort((left, right) => left.position.compareTo(right.position));
    expect(items.map((row) => row.trackId), [_second.id, _first.id]);
    final history = {
      for (final row in archive.database.history) row.trackId: row,
    };
    expect(history[_first.id]!.lastPositionMs, 32000);
    expect(history[_first.id]!.playCount, 1);
    expect(history[_second.id]!.lastPositionMs, 99500);
    expect(history[_second.id]!.playCount, 2);
    expect(archive.preferences.themeMode, ThemeMode.light);
    expect(archive.preferences.volume, 0.42);
    expect(archive.preferences.muted, isTrue);
    expect(archive.preferences.lyricOffsetsMs, {_first.id: 1250});
    final session = archive.preferences.playbackSession!;
    expect(session.queueIds, [_first.id, _second.id, _first.id]);
    expect(session.currentIndex, 2);
    expect(session.position, const Duration(milliseconds: 18250));
    expect(session.nextUpIds, [_second.id]);
    final encoded = utf8.decode(bytes);
    for (final privateValue in [
      _credentials.accessToken,
      _credentials.refreshToken,
      _device,
      _operation,
      _grant,
    ]) {
      expect(encoded, isNot(contains(privateValue)));
    }
    expect(await tokens.read(), same(_credentials));
    expect(playback.status, PlaybackStatus.paused);
    expect(engine.loads, 0);
    expect(engine.plays, 0);
    expect(requests, 0);
  });

  test('export flushes the latest paused position and retains the exact queue occurrence without loading audio', () async {
    final playback = graph.playbackCoordinator;
    await playback.seek(const Duration(milliseconds: 65250));
    final archive = const BackupArchiveCodec().decode(
      await graph.captureBackupArchive(),
    );
    expect(archive.preferences.playbackSession!.currentIndex, 2);
    expect(
      archive.preferences.playbackSession!.position,
      const Duration(milliseconds: 65250),
    );
    expect(archive.preferences.playbackSession!.position, playback.position);
    expect(playback.status, PlaybackStatus.paused);
    expect(engine.loads, 0);
    expect(engine.plays, 0);
    expect(requests, 0);
  });

  test('a rejected session save prevents an archive with stale progress and explicit retry saves the current position', () async {
    store.rejectSessionWrites = true;
    final playback = graph.playbackCoordinator;
    await playback.seek(const Duration(milliseconds: 65250));
    expect(playback.position, const Duration(milliseconds: 65250));
    expect(
      preferences.playbackSession!.position,
      const Duration(milliseconds: 18250),
    );
    final writesBeforeExport = store.writes
        .where((key) => key.endsWith('tuneberth.playback.session'))
        .length;
    await expectLater(graph.captureBackupArchive(), throwsStateError);
    expect(
      store.writes
          .where((key) => key.endsWith('tuneberth.playback.session'))
          .length,
      writesBeforeExport + 1,
    );
    expect(
      preferences.playbackSession!.position,
      const Duration(milliseconds: 18250),
    );
    expect(await database.getAllTracks(), hasLength(2));
    expect(engine.disposals, 0);
    store.rejectSessionWrites = false;
    final archive = const BackupArchiveCodec().decode(
      await graph.captureBackupArchive(),
    );
    expect(
      archive.preferences.playbackSession!.position,
      const Duration(milliseconds: 65250),
    );
    expect(playback.status, PlaybackStatus.paused);
    expect(engine.loads, 0);
    expect(engine.plays, 0);
    expect(requests, 0);
  });

  test('retirement waits an admitted durable capture and rejects every new export before closing SQLite', () async {
    final gate = heldRead = _Gate();
    // flushSession first confirms its own write/readback. Hold the subsequent
    // BackupExportService durable snapshot read, while its library lease lives.
    store
      ..readsBeforeHold = 1
      ..readGate = gate;
    final exporting = graph.captureBackupArchive();
    await gate.entered.future;
    var retired = false;
    final retiring = graph.retireForRestore();
    unawaited(retiring.then((_) => retired = true));
    expect(() => graph.captureBackupArchive(), throwsStateError);
    await _turns();
    expect(retired, isFalse);
    expect(engine.disposals, 0);
    expect(graph.hasReleasedGraphResources, isFalse);
    expect(await database.getAllTracks(), hasLength(2));
    gate.open();
    final archive = const BackupArchiveCodec().decode(await exporting);
    expect(archive.database.favorites.single.trackId, _second.id);
    expect(archive.database.playlists, hasLength(2));
    expect(archive.preferences.playbackSession!.currentIndex, 2);
    await retiring;
    expect(retired, isTrue);
    expect(graph.hasReleasedGraphResources, isTrue);
    expect(engine.disposals, 1);
    expect(engine.loads, 0);
    expect(engine.plays, 0);
    expect(requests, 0);
    expect(() => graph.captureBackupArchive(), throwsStateError);
    await expectLater(
      database.getAllTracks(),
      throwsA(isA<DatabaseException>()),
    );
  });

  test(
    'an in-memory preview without persistent stores has no export capability',
    () async {
      final preview = AppDependencies.createInMemory();
      addTearDown(preview.dispose);
      expect(preview.canExportBackup, isFalse);
      await expectLater(preview.captureBackupArchive(), throwsStateError);
    },
  );
}
