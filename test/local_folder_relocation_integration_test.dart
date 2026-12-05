import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:tuneberth/app/app_dependencies.dart';
import 'package:tuneberth/core/storage/app_preferences.dart';
import 'package:tuneberth/core/storage/music_database.dart';
import 'package:tuneberth/features/library/data/local_path_identity.dart';
import 'package:tuneberth/features/library/data/m3u_playlist_service.dart';
import 'package:tuneberth/features/library/domain/music_track.dart';
import 'package:tuneberth/features/playback/domain/playback_engine.dart';
import 'package:tuneberth/features/playback/domain/playback_source.dart';

import 'playback_session_and_queue_test.dart' show SessionTestEngine;

/// Exercises the real application wiring, durable SQLite, preference mirror,
/// local scanner and M3U matching together. Only actual audio output is replaced.
void main() {
  late Directory fixture;
  late Directory original;
  late Directory relocated;
  late String databasePath;
  late AppPreferences preferences;
  late MusicDatabase database;
  late AppDependencies dependencies;
  late _RecordingEngine engine;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    preferences = AppPreferences.fromSharedPreferences(
      await SharedPreferences.getInstance(),
    );
    final temp = await Directory.systemTemp.createTemp('tuneberth-rebind-e2e-');
    fixture = Directory(await temp.resolveSymbolicLinks());
    original = await Directory(p.join(fixture.path, '原音乐 #1')).create();
    relocated = Directory(p.join(fixture.path, '新的音乐 %2'));
    await File(p.join(original.path, '第一首.wav')).writeAsBytes([1, 2, 3]);
    final album = await Directory(p.join(original.path, '专辑')).create();
    await File(p.join(album.path, '第二首.wav')).writeAsBytes([4, 5, 6, 7]);
    await preferences.setLocalFolders([original.path]);
    databasePath = p.join(fixture.path, 'library.db');
    database = await MusicDatabase.open(customPath: databasePath);
    engine = _RecordingEngine();
    dependencies = AppDependencies.createInMemory(
      database: database,
      preferences: preferences,
      playbackEngine: engine,
    );
    await dependencies.libraryController.initialize();
    await dependencies.libraryController.syncLocal();
  });

  tearDown(() async {
    await dependencies.dispose();
    await fixture.delete(recursive: true);
  });

  Future<void> settlePlayback() async {
    await Future<void>.delayed(Duration.zero);
    await dependencies.playbackCoordinator.flushSession();
  }

  test('application relocation preserves collections, history, lyrics and a playing session across reopen', () async {
    final library = dependencies.libraryController;
    final local = library.rawTracks.toList()
      ..sort((a, b) => a.fileName.compareTo(b.fileName));
    expect(local, hasLength(2));
    final originalBytes = <String, List<int>>{};
    for (final track in local) {
      originalBytes[track.id] = await File(track.filePath).readAsBytes();
    }
    final first = local.first;
    final second = local.last;
    const cloud = MusicTrack(
      id: '115:rebind-cloud',
      sourceId: 'rebind-cloud',
      sourceType: MusicSourceType.cloud115,
      title: '歌单中的网盘曲目',
    );
    await database.upsertTracks([cloud]);
    // Recreate the graph so cloud metadata is hydrated through the normal DB
    // projection rather than injecting tracks into the controller under test.
    await dependencies.dispose();
    database = await MusicDatabase.open(customPath: databasePath);
    engine = _RecordingEngine();
    dependencies = AppDependencies.createInMemory(
      database: database,
      preferences: preferences,
      playbackEngine: engine,
    );
    await dependencies.libraryController.initialize();
    final currentLibrary = dependencies.libraryController;
    final currentPlayback = dependencies.playbackCoordinator;
    await currentLibrary.setFavorites([first.id, second.id], true);
    final order = [second.id, cloud.id, first.id];
    final playlist = await currentLibrary.createPlaylistWithTracks(
      '保留次序',
      order,
    );
    expect(playlist, isNotNull);
    await database.recordPlayback(
      second.id,
      positionMs: 17000,
      incrementPlayCount: true,
    );
    await currentPlayback.playQueue([first, cloud, second]);
    await settlePlayback();
    await currentPlayback.seek(const Duration(seconds: 42));
    await currentPlayback.setLyricOffset(const Duration(milliseconds: 1250));
    await settlePlayback();
    final before = await database.getRecentHistory();
    final beforeFirst = before.singleWhere(
      (entry) => entry.trackId == first.id,
    );
    final beforeSecond = before.singleWhere(
      (entry) => entry.trackId == second.id,
    );
    expect(beforeFirst.playCount, 1);
    final oldExport = M3uPlaylistService().export('原列表', [first, second]);

    await original.rename(relocated.path);
    expect(await original.exists(), isFalse);
    final result = await dependencies.relocateLocalFolder(
      original.path,
      relocated.path,
    );

    expect(result, isNotNull);
    expect(result!.warning, isNull);
    expect(result.result.affectedTrackIds, {first.id, second.id});
    expect(currentLibrary.localFolders, [relocated.path]);
    expect(preferences.localFolders, [relocated.path]);
    final moved = {
      for (final track in currentLibrary.rawTracks) track.id: track,
    };
    for (final track in local) {
      final replacement = moved[track.id]!;
      expect(replacement.localIdentityPinned, isTrue);
      expect(
        LocalPathIdentity.samePath(
          replacement.filePath,
          p.join(
            relocated.path,
            p.relative(track.filePath, from: original.path),
          ),
        ),
        isTrue,
      );
      expect(
        await File(replacement.filePath).readAsBytes(),
        originalBytes[track.id],
      );
    }
    expect(currentLibrary.favoriteIds, {first.id, second.id});
    expect(currentLibrary.playlists.single.trackIds, order);
    expect(currentPlayback.queue.map((track) => track.id), [
      first.id,
      cloud.id,
      second.id,
    ]);
    expect(currentPlayback.currentTrack!.filePath, moved[first.id]!.filePath);
    expect(currentPlayback.isPlaying, isTrue);
    expect(currentPlayback.position, const Duration(seconds: 42));
    expect(engine.sources, hasLength(2));
    expect(
      LocalPathIdentity.samePath(
        engine.sources.last.uri.toFilePath(),
        moved[first.id]!.filePath,
      ),
      isTrue,
    );
    expect(engine.delegate.loads.last, const Duration(seconds: 42));
    expect(
      preferences.lyricOffsetFor(first.id),
      const Duration(milliseconds: 1250),
    );
    await settlePlayback();
    final after = await database.getRecentHistory();
    final afterFirst = after.singleWhere((entry) => entry.trackId == first.id);
    final afterSecond = after.singleWhere(
      (entry) => entry.trackId == second.id,
    );
    expect(afterFirst.playCount, beforeFirst.playCount);
    expect(afterFirst.lastPositionMs, 42000);
    expect(afterSecond.playCount, beforeSecond.playCount);
    expect(afterSecond.lastPositionMs, beforeSecond.lastPositionMs);
    expect(
      M3uPlaylistService()
          .match(M3uPlaylistService().parse(oldExport), moved.values.toList())
          .trackIds,
      [first.id, second.id],
    );

    await dependencies.dispose();
    // Simulate a crash after DB commit but before the preference mirror write.
    await preferences.setLocalFolders([original.path]);
    database = await MusicDatabase.open(customPath: databasePath);
    engine = _RecordingEngine();
    dependencies = AppDependencies.createInMemory(
      database: database,
      preferences: preferences,
      playbackEngine: engine,
    );
    await dependencies.libraryController.initialize();
    await dependencies.playbackCoordinator.restoreSession();

    expect(dependencies.libraryController.localFolders, [relocated.path]);
    expect(preferences.localFolders, [relocated.path]);
    expect(dependencies.libraryController.favoriteIds, {first.id, second.id});
    expect(dependencies.libraryController.playlists.single.trackIds, order);
    expect(dependencies.playbackCoordinator.queue.map((track) => track.id), [
      first.id,
      cloud.id,
      second.id,
    ]);
    expect(dependencies.playbackCoordinator.status, PlaybackStatus.paused);
    expect(
      dependencies.playbackCoordinator.position,
      const Duration(seconds: 42),
    );
    expect(
      dependencies.playbackCoordinator.currentTrack!.filePath,
      moved[first.id]!.filePath,
    );
    expect(
      dependencies.playbackCoordinator.lyricOffset,
      const Duration(milliseconds: 1250),
    );
    expect(
      engine.sources,
      isEmpty,
      reason: 'Session restoration must not auto-open or play audio',
    );
    final inspected = await databaseFactoryFfi.openDatabase(
      databasePath,
      options: OpenDatabaseOptions(singleInstance: false),
    );
    try {
      expect(await inspected.getVersion(), 6);
      expect(await inspected.rawQuery('PRAGMA foreign_key_check'), isEmpty);
    } finally {
      await inspected.close();
    }
  });

  test('reusing an old path and reimporting the moved file never steals its pinned identity', () async {
    final initial = dependencies.libraryController.rawTracks.toList();
    final first = initial.first;
    final originalPath = first.filePath;
    await dependencies.libraryController.setFavorites([first.id], true);
    final exported = M3uPlaylistService().export('旧列表', [first]);
    await original.rename(relocated.path);
    await dependencies.relocateLocalFolder(original.path, relocated.path);
    final moved = (await database.getTrackById(first.id))!;

    final replacement = File(originalPath);
    await replacement.parent.create(recursive: true);
    await replacement.writeAsBytes([8, 9, 10, 11, 12]);
    await dependencies.libraryController.addLocalFolder(original.path);
    var all = dependencies.libraryController.rawTracks;
    final newFile = all.singleWhere(
      (track) => LocalPathIdentity.samePath(track.filePath, originalPath),
    );
    expect(newFile.id, isNot(first.id));
    expect(newFile.localIdentityPinned, isTrue);
    expect(dependencies.libraryController.isFavorite(newFile.id), isFalse);
    expect(dependencies.libraryController.isFavorite(first.id), isTrue);

    final imported = await dependencies.libraryController.importLocalFiles([
      moved.filePath,
      originalPath,
    ]);
    expect(imported.tracks.map((track) => track.id), [first.id, newFile.id]);
    await dependencies.libraryController.syncLocal();
    all = dependencies.libraryController.rawTracks;
    expect(all, hasLength(initial.length + 1));
    expect((await database.getTrackById(first.id))!.filePath, moved.filePath);
    expect((await database.getTrackById(newFile.id))!.filePath, originalPath);
    final m3u = M3uPlaylistService();
    expect(m3u.match(m3u.parse(exported), all).trackIds, [first.id]);
    expect(m3u.localFilesToImport(m3u.parse(exported), all), isEmpty);
    expect(await replacement.readAsBytes(), [8, 9, 10, 11, 12]);
  });
}

final class _RecordingEngine implements PlaybackEngine {
  final delegate = SessionTestEngine();
  final sources = <PlaybackSource>[];
  @override
  Stream<PlaybackState> get states => delegate.states;
  @override
  Future<void> load(
    PlaybackSource source, {
    Duration position = Duration.zero,
  }) {
    sources.add(source);
    return delegate.load(source, position: position);
  }

  @override
  Future<void> play() => delegate.play();
  @override
  Future<void> pause() => delegate.pause();
  @override
  Future<void> seek(Duration position) => delegate.seek(position);
  @override
  Future<void> stop() => delegate.stop();
  @override
  Future<void> setVolume(double volume) => delegate.setVolume(volume);
  @override
  Future<void> setMuted(bool muted) => delegate.setMuted(muted);
  @override
  Future<List<AudioOutputDeviceInfo>> listAudioDevices() =>
      delegate.listAudioDevices();
  @override
  Future<void> setAudioDevice(String deviceId) =>
      delegate.setAudioDevice(deviceId);
  @override
  Future<void> dispose() => delegate.dispose();
}
